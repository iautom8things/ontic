defmodule OnticWeb.AskPill do
  @moduledoc """
  The pill at the edge of every page for the questions kept in sight
  (ontic.web.shell.req.ask_kept).

  The ask window hands a question over with `Keep in sight`, or when its page is left before
  the answer was seen. The browser holds the list (assets/js/ask_kept.js), at most five, and
  sends it with each connect, so the pill stands on the next page at once. What it says comes
  from `OnticWeb.AskKept`. A tap opens the window with the question and its answer, on
  whatever page they are. With more than one the pill shows the last that changed, and a tap opens the list.

  A question about a pull request whose checks ran follows them too (`OnticWeb.AskChecks`). An
  answer that waits to be read goes before a count, and how the checks ended goes before both.
  """
  use OnticWeb, :live_component

  import OnticWeb.ShellComponents, only: [lamp: 1]

  alias OnticWeb.{AskChecks, AskKept, AskSheet}

  @id "shell-ask-pill"
  @most 5

  @doc "Keeps the question `entry` in sight."
  @spec keep(map()) :: :ok
  def keep(entry), do: send_update(__MODULE__, id: @id, keep: entry)

  @doc "Says which question the window shows now, so the pill does not show it too."
  @spec shown(String.t() | nil) :: :ok
  def shown(id), do: send_update(__MODULE__, id: @id, shown: id)

  @doc "The answer to question `id` ended in the open window, so only its checks can be left to keep."
  @spec seen(String.t()) :: :ok
  def seen(id), do: send_update(__MODULE__, id: @id, seen: id)

  @doc "Passes on what `OnticWeb.AskKept` told this page."
  @spec told(String.t(), AskKept.told()) :: :ok
  def told(id, told), do: send_update(__MODULE__, id: @id, told: {id, told})

  @impl Phoenix.LiveComponent
  def mount(socket) do
    list = if connected?(socket), do: OnticWeb.Live.Shell.kept_questions(), else: []
    {:ok, socket |> assign(items: [], shown: nil, moved: nil, list?: false) |> load(list)}
  end

  @impl Phoenix.LiveComponent
  def update(%{keep: entry}, socket), do: {:ok, load(socket, [entry | socket.assigns.items])}
  def update(%{shown: id}, socket), do: {:ok, socket |> assign(shown: id) |> read(id)}
  def update(%{seen: id}, socket), do: {:ok, socket |> seen_end(id) |> read(id)}
  def update(%{told: {id, told}}, socket), do: {:ok, hear(socket, id, told)}
  def update(assigns, socket), do: {:ok, assign(socket, assigns)}

  # The list of this browser, which another tab or a page left behind can have changed.
  defp load(socket, list) do
    known = Map.new(socket.assigns.items, &{&1["id"], &1})
    items = for %{} = item <- list, item = known[item["id"]] || entry(item), uniq: true, do: item
    socket = assign(socket, items: Enum.take(items, @most))

    for %{"id" => id, "to" => to} = item <- socket.assigns.items,
        not is_map_key(known, id),
        reduce: socket do
      socket ->
        id
        |> AskKept.watch(
          %{said: item["said"], about: item["about"], at: item["at"]},
          to,
          item["checks"]
        )
        |> Enum.reduce(socket, &hear(&2, id, &1))
    end
  end

  # It comes from the browser, so only what is there in the right shape goes on.
  defp entry(%{"id" => id, "about" => about, "said" => said, "to" => %{} = to} = item)
       when is_binary(id) and is_binary(about) and is_binary(said) do
    to =
      for {key, value} <- Map.take(to, ~w(name slug instance)),
          is_binary(value),
          into: %{},
          do: {key, value}

    %{
      "id" => id,
      "about" => String.slice(about, 0, 300),
      "said" => String.slice(said, 0, 4_000),
      "at" => if(is_integer(item["at"]), do: item["at"], else: 0),
      "to" => to,
      "url" => page(item["url"]),
      "state" => if(is_binary(item["state"]), do: item["state"], else: "working"),
      "seen" => item["seen"] == true,
      "checks" => AskChecks.target(item["checks"]),
      # How the checks stand, and whether they saw the end of them.
      "now" => nil,
      "read" => false
    }
  end

  defp entry(_other), do: nil

  defp page("/" <> rest = url), do: if(String.starts_with?(rest, ["/", "\\"]), do: "/", else: url)
  defp page(_none), do: "/"

  defp drop(socket, id) do
    items = Enum.reject(socket.assigns.items, &(&1["id"] == id))

    socket
    |> assign(items: items, list?: socket.assigns.list? and length(items) > 1)
    |> push_event("ask:dropped", %{id: id})
  end

  # The window shows how both stand. What still runs stays.
  defp read(socket, id) do
    item = Enum.find(socket.assigns.items, &(&1["id"] == id))

    cond do
      item == nil -> socket
      over?(item) and item["seen"] -> drop(socket, id)
      over?(item) and item["checks"] != nil -> swap(socket, %{item | "read" => true})
      true -> socket
    end
  end

  defp over?(%{"checks" => nil}), do: true
  defp over?(%{"now" => now}), do: now != nil and now.over?

  defp seen_end(socket, id) do
    case Enum.find(socket.assigns.items, &(&1["id"] == id)) do
      %{"seen" => false} = item -> socket |> swap(%{item | "seen" => true}) |> store(id)
      _done -> socket
    end
  end

  defp swap(socket, now) do
    items = Enum.map(socket.assigns.items, &if(&1["id"] == now["id"], do: now, else: &1))
    assign(socket, items: items)
  end

  # The browser keeps no reading of the checks: the next page reads them again.
  defp store(socket, id) do
    item = Enum.find(socket.assigns.items, &(&1["id"] == id))
    push_event(socket, "ask:kept", Map.drop(item, ~w(now read)))
  end

  defp hear(socket, id, told) do
    case Enum.split_with(socket.assigns.items, &(&1["id"] == id)) do
      {[item], rest} ->
        now = heard(item, told)

        cond do
          now == item ->
            socket

          # The last that changed stands first. Words that still come and a count that moves
          # on are no change, and neither is the first reading of the checks.
          now["state"] == item["state"] and
              (item["now"] == nil or now["now"].key == item["now"].key) ->
            swap(socket, now)

          true ->
            socket |> assign(items: [now | rest], moved: id) |> store(id)
        end
        |> then(&if(&1.assigns.shown == id, do: read(&1, id), else: &1))

      {[], _all} ->
        socket
    end
  end

  defp heard(item, {:sent, to, _words}), do: %{item | "to" => to}
  defp heard(item, {:answer, %{state: state}}), do: %{item | "state" => to_string(state)}

  defp heard(item, {:checks, now}),
    do: %{item | "now" => now, "read" => item["read"] and now.over?}

  defp heard(item, {:refused, _to, _words}), do: %{item | "state" => "failed"}
  defp heard(item, :failed), do: %{item | "state" => "failed"}
  # An answer that ended is there, wherever its thread is now.
  defp heard(%{"state" => state} = item, {:away, _why}) when state in ["done", "stopped"],
    do: item

  # The thread does not have it before its machine is back.
  defp heard(%{"state" => "kept"} = item, {:away, :unsent}), do: item
  defp heard(item, {:away, :unsent}), do: %{item | "state" => "lost"}
  defp heard(item, {:away, why}), do: %{item | "state" => to_string(why)}

  @impl Phoenix.LiveComponent
  def handle_event("list", %{"kept" => list}, socket) when is_list(list) do
    ids = MapSet.new(list, &(is_map(&1) && &1["id"]))
    socket = update(socket, :items, fn items -> Enum.filter(items, &(&1["id"] in ids)) end)
    {:noreply, load(socket, list)}
  end

  def handle_event("open", %{"id" => id} = params, socket) do
    if item = Enum.find(socket.assigns.items, &(&1["id"] == id)) do
      AskSheet.reopen(item, "ask-kept", params["here"] == true)
    end

    {:noreply, assign(socket, list?: false)}
  end

  def handle_event("open", _params, socket), do: {:noreply, assign(socket, list?: true)}
  def handle_event("shut", _params, socket), do: {:noreply, assign(socket, list?: false)}
  def handle_event("drop", %{"id" => id}, socket), do: {:noreply, drop(socket, id)}

  @impl Phoenix.LiveComponent
  def render(assigns) do
    assigns = assign(assigns, open: Enum.reject(assigns.items, &(&1["id"] == assigns.shown)))

    ~H"""
    <div id={@id} phx-hook=".AskPill" phx-target={@myself} class="contents">
      <div
        id="ask-kept"
        data-snap-ui
        class="pointer-events-none fixed inset-x-4 bottom-4 layer-header flex min-h-1 justify-end"
      >
        <div
          :if={@open != []}
          id="ask-kept-pill"
          class="pointer-events-auto flex max-w-(--o-layout-panel) min-w-0 items-center rounded-full border border-edge bg-raised pr-1 shadow-raise"
        >
          <button
            id="ask-kept-open"
            type="button"
            data-ask-open={if(length(@open) == 1, do: hd(@open)["id"], else: "")}
            aria-haspopup="dialog"
            class="o-button min-h-(--o-control) min-w-0 shrink gap-2 rounded-full pl-3 text-meta max-desk:min-h-(--o-hit)"
          >
            <.state item={hd(@open)} moved={hd(@open)["id"] == @moved} />
            <span class="min-w-0 truncate text-graphite">{short(hd(@open)["about"])}</span>
            <b :if={length(@open) > 1} class="shrink-0 font-semibold text-ink">
              +{length(@open) - 1}
            </b>
          </button>
          <.icon_button
            id="ask-kept-drop"
            icon="hero-x-mark"
            label={"Remove " <> hd(@open)["about"]}
            size="sm"
            round
            phx-click={JS.push("drop", value: %{id: hd(@open)["id"]}, target: @myself)}
          />
        </div>
      </div>
      <p class="sr-only" role="status">
        <span :if={@open != [] and face(hd(@open)).news}>
          {face(hd(@open)).news}: {hd(@open)["about"]}
        </span>
      </p>
      <.sheet
        :if={@list? and length(@open) > 1}
        id="ask-kept-list"
        desk={:popover}
        width={:panel}
        anchor="#ask-kept"
        follow
        trigger="#ask-kept-open"
        search={false}
        role="dialog"
        aria-label="Questions in sight"
        close={JS.push("shut", target: @myself)}
      >
        <ul class="grid gap-1">
          <li
            :for={item <- @open}
            id={"ask-kept-" <> item["id"]}
            class="flex min-w-0 items-center gap-1"
          >
            <button
              type="button"
              data-ask-open={item["id"]}
              class="grid min-h-(--o-hit) min-w-0 flex-1 content-center justify-items-start gap-0.5 rounded-md px-2 py-1.5 text-left hover:bg-hover"
            >
              <span class="w-full truncate text-body-sm text-ink">{item["said"]}</span>
              <span class="flex w-full min-w-0 items-center gap-2 text-meta">
                <.state item={item} />
                <span class="min-w-0 truncate text-graphite">{item["about"]}</span>
              </span>
            </button>
            <.icon_button
              id={"ask-kept-drop-" <> item["id"]}
              icon="hero-x-mark"
              label={"Remove " <> item["about"]}
              size="sm"
              phx-click={JS.push("drop", value: %{id: item["id"]}, target: @myself)}
            />
          </li>
        </ul>
      </.sheet>
      <script :type={Phoenix.LiveView.ColocatedHook} name=".AskPill">
        import {here, keptQuestions} from "@/js/ask_kept.js"

        const GAP = 8
        export default {
          mounted() {
            this.el.addEventListener("click", e => {
              const id = e.target.closest?.("[data-ask-open]")?.dataset.askOpen
              if (id !== undefined) this.pushEventTo(this.el, "open", id ? {id, here: here(id)} : {})
            })
            this.list = () => this.pushEventTo(this.el, "list", {kept: keptQuestions()})
            window.addEventListener("ontic:kept", this.list)
            // It stands above what is docked at the bottom: the phone's tabs, a composer.
            this.sizes = new ResizeObserver(() => this.place())
            this.place()
            window.addEventListener("resize", this.place = this.place.bind(this))
          },
          updated() { this.place() },
          place() {
            const pill = this.el.querySelector("#ask-kept-pill"), shown = el => el?.getClientRects().length
            // The page ends that much later (app.css). A :has() rule there would restyle the whole page.
            document.documentElement.toggleAttribute("data-ask-kept", !!pill)
            const all = names => [...document.querySelectorAll(names)].filter(shown).map(el => (this.sizes.observe(el), el.getBoundingClientRect()))
            let bottom = Math.min(innerHeight, ...all("[data-band=bottom], #phone-update-button").map(r => r.top)) - GAP * 2
            let right = GAP * 2
            for (const el of [document.getElementById("toasts")].filter(Boolean)) this.sizes.observe(el)
            if (pill) {
              const {width, height} = pill.getBoundingClientRect()
              // What stands at the right side stays free: an open panel, and the thread's commands,
              // which wait a little further right until they come out.
              for (const r of all("#thread-commands-strip, .o-side[data-side] > figure")) {
                if (r.bottom > bottom - height && r.top < bottom) right = Math.max(right, innerWidth - Math.min(r.left, innerWidth - r.width - GAP * 2) + GAP)
              }
              // And it steps up over a toast and what floats above the composer.
              const over = all("#toasts > :not([hidden]), #ask-pill").sort((a, b) => b.bottom - a.bottom)
              for (const r of over) {
                if (r.right > innerWidth - right - width && r.left < innerWidth - right && r.bottom > bottom - height && r.top < bottom) bottom = r.top - GAP
              }
            }
            const style = "bottom: " + Math.round(innerHeight - bottom) + "px; right: " + Math.round(right) + "px"
            if (style !== this.style) this.js().setAttribute(this.el.querySelector("#ask-kept"), "style", this.style = style)
          },
          destroyed() {
            this.sizes.disconnect()
            window.removeEventListener("ontic:kept", this.list)
            window.removeEventListener("resize", this.place)
          },
        }
      </script>
    </div>
    """
  end

  # The number tells pull requests apart, so it has to fit on the phone.
  defp short(about), do: String.replace(about, ~r{\Apull request [^/]+/}, "")

  attr :item, :map, required: true
  attr :moved, :boolean, default: false, doc: "it changed while this page is open"

  defp state(assigns) do
    assigns = assign(assigns, face: face(assigns.item))

    ~H"""
    <.lamp
      kind={@face.lamp}
      variant={:text}
      id={@moved && "ask-kept-now-" <> @face.key}
      data-ask-state={@face.key}
      class={@moved && "animate-pop-in"}
    >
      {@face.text}
    </.lamp>
    """
  end

  # What the pill says of a question. `news` is read out, so a count that moves on has none.
  defp face(%{"state" => state, "now" => now} = item) do
    if now && ((now.over? and not item["read"]) or item["seen"]) do
      news = if now.over?, do: now.text, else: checks_news(now.key)
      %{key: now.key, lamp: now.lamp, text: now.text, news: news}
    else
      text = words(state)
      news = if state not in ~w(queued working), do: text
      %{key: state, lamp: lamp_kind(state), text: text, news: news}
    end
  end

  defp checks_news("new"), do: "New commit"
  defp checks_news("failing"), do: "A check failed"
  defp checks_news("offline"), do: "Out of reach"
  defp checks_news(_running), do: nil

  defp lamp_kind("done"), do: "done"
  defp lamp_kind("waiting"), do: "turn"
  defp lamp_kind(state) when state in ~w(stopped failed gone), do: "stuck"
  defp lamp_kind(state) when state in ~w(lost offline kept), do: "quiet"
  defp lamp_kind(_working), do: "live"

  defp words("done"), do: "Answered"
  defp words("waiting"), do: "Waits for you"
  defp words("stopped"), do: "No answer"
  defp words("failed"), do: "Not sent"
  defp words("gone"), do: "Thread is gone"
  defp words("offline"), do: "Out of reach"
  defp words("kept"), do: "Not delivered yet"
  defp words("lost"), do: "In its thread"
  defp words(_working), do: "Answering"
end
