defmodule OnticWeb.AboutSheet do
  @moduledoc """
  What a question is about, large, over whatever page the owner answers it on
  (ontic.attention.question_shows).

  The tiles on a question's card (`OnticWeb.ObjectComponents`) open it. It is on every page as
  `#shell-about`, so a picture or a widget opens the same on Home, in the thread and on the
  phone. A decision's answer buttons stand under it, and an answer there does what it does on
  the card. A question with fields of its own is answered on its card, one tap away.

  It reads the copies the hold keeps (`Ontic.Holds.About`), never the thread or the file. Those
  of a linked machine's question come over the link once it opens, and its answer goes back
  there. Only a file without a copy is copied when it opens, on the machine that asked, and the
  sheet says that it shows the file as it is now.

  What a linked machine did not send yet has its place at once (`OnticWeb.LinkedPlace`). It is
  asked for a few more times while that machine is up, and when it is back, which
  `OnticWeb.Live.Shell` tells with `fleet_changed/0`.
  """
  use OnticWeb, :live_component

  import OnticWeb.Components.HoldWords, only: [agent_words: 1]

  import OnticWeb.ObjectComponents,
    only: [approval_failed: 1, chose: 1, own_words_opts: 2, pinned_choices: 1, waits_words: 1]

  alias Ontic.{Attachments, Holds}
  alias Ontic.Agents.Presence
  alias Ontic.Attention.Row
  alias Ontic.Fleet.{KeptAnswers, Remote}
  alias Ontic.Holds.{About, Hold, Words}
  alias OnticWeb.Live.Shell
  alias OnticWeb.{LinkedPlace, Markdown, PartComponents, WidgetController}
  alias OnticWeb.ThreadLive.{Home, RemoteHolds, Thread}

  @id "shell-about"

  @doc """
  The JS that opens item `n` of a question from the control `from`. `id` is the hold's, or the
  row's of a linked machine's hold. `place` is where a settled one of those is read again.
  """
  @spec open(String.t(), non_neg_integer(), String.t(), map() | nil) :: JS.t()
  def open(id, n, from, place \\ nil),
    do: JS.push("open", target: "#" <> @id, value: %{hold: id, n: n, from: from, place: place})

  @doc "Tells the sheet of the calling page that a linked machine went or came back."
  @spec fleet_changed() :: :ok
  def fleet_changed, do: send_update(__MODULE__, id: @id, fleet_changed: true)

  @impl Phoenix.LiveComponent
  def mount(socket),
    do: {:ok, assign(socket, hold: nil, row: nil, sent: nil, there: :up, late: nil, tries: 0)}

  @impl Phoenix.LiveComponent
  def update(%{fleet_changed: true}, %{assigns: %{hold: %Hold{}, row: %Row{}}} = socket),
    do: {:ok, follow(socket)}

  def update(%{fleet_changed: true}, socket), do: {:ok, socket}

  def update(%{again: {ref, n, tries}}, socket) do
    case socket.assigns do
      %{hold: %Hold{ref: ^ref}, n: ^n, tries: ^tries, late: late, there: :up} when late != nil ->
        {:ok, load(socket)}

      _moved_on ->
        {:ok, socket}
    end
  end

  def update(assigns, socket), do: {:ok, assign(socket, assigns)}

  # The answers under it follow the machine too, and what is typed stays.
  defp follow(%{assigns: %{row: row, there: was, late: late}} = socket) do
    there = LinkedPlace.state(row.data.instance)
    row = %{row | data: %{row.data | down: there != :up}}
    socket = assign(socket, row: row, there: there)

    cond do
      late != nil and there == :up and was != :up -> socket |> assign(:tries, 0) |> load()
      late != nil and there != :up -> assign(socket, :shown, :loading)
      true -> socket
    end
  end

  @impl Phoenix.LiveComponent
  def handle_event("open", %{"hold" => id, "n" => n, "from" => from} = params, socket)
      when is_binary(id) and is_integer(n) and is_binary(from) do
    case {find(id), params["place"]} do
      {{%Hold{}, _row} = found, _place} ->
        {:noreply, open_at(socket, found, n, from)}

      {nil, %{"instance" => "" <> _ = name, "thread" => "" <> _ = slug, "ref" => "" <> _ = ref}} ->
        read = fn -> Remote.get_hold(name, slug, ref) end
        {:noreply, start_async(socket, {:find, name, n, from}, read)}

      _gone ->
        {:noreply, socket}
    end
  end

  def handle_event("show", %{"n" => n}, %{assigns: %{hold: %Hold{}}} = socket),
    do: {:noreply, show(socket, String.to_integer(n))}

  def handle_event("retry", _params, %{assigns: %{hold: %Hold{}}} = socket),
    do: {:noreply, socket |> assign(:tries, 0) |> load()}

  def handle_event("close", _params, socket), do: {:noreply, close(socket)}

  def handle_event("att_decide", %{"choice" => choice} = params, socket) do
    answer = [choice: choice, note: Words.clean(params["note"])]
    {:noreply, send_peer(socket, "decide", answer)}
  end

  def handle_event("att_remote", %{"decision" => "dismiss"} = params, socket) do
    row = socket.assigns.row
    {:noreply, send_peer(socket, "dismiss", if(row, do: own_words_opts(row, params), else: []))}
  end

  def handle_event(
        "answer_decision_ask",
        %{"choice" => choice} = params,
        %{assigns: %{hold: %Hold{id: id}}} = socket
      ) do
    note = Words.clean(params["note"])
    done = Shell.decision_flash(Words.kept(choice, note), %{id: id})
    {:noreply, decide(socket, fn -> Holds.answer_decision(id, choice, note) end, done)}
  end

  def handle_event("deny_hold", params, %{assigns: %{hold: %Hold{id: id}}} = socket) do
    note = Words.clean(params["note"])
    {:noreply, decide(socket, fn -> Holds.deny(:owner, id, note) end, "Dismissed.")}
  end

  def handle_event(_late, _params, socket), do: {:noreply, socket}

  @impl Phoenix.LiveComponent
  def handle_async({:load, ref, n}, result, %{assigns: %{hold: %Hold{ref: ref}, n: n}} = socket) do
    {socket, loaded} =
      case result do
        {:ok, {:opened, item, loaded}} -> {assign(socket, item: item, now?: true), loaded}
        {:ok, loaded} -> {socket, loaded}
        {:exit, _reason} -> {socket, {:error, "This could not be loaded."}}
      end

    case loaded do
      {:away, words} -> {:noreply, wait(socket, words)}
      loaded -> {:noreply, assign(socket, shown: shown(socket.assigns, loaded), late: nil)}
    end
  end

  def handle_async({:find, name, n, from}, result, socket) do
    with {:ok, {:ok, %{"entry" => %{} = json}}} <- result,
         %{row: %Row{data: %{hold: hold}} = row} <- RemoteHolds.decode(json, name) do
      {:noreply, open_at(socket, {hold, row}, n, from)}
    else
      {:ok, {:error, why}} when why in [:gone, :not_found] ->
        Shell.flash(:error, "This is no longer on #{name}.")
        {:noreply, socket}

      _unread ->
        Shell.flash(:error, "This could not be loaded from #{name}.")
        {:noreply, socket}
    end
  end

  def handle_async({:decide, ref, name, decision, answer}, result, socket) do
    gone = "Already settled on #{name}. Nothing changed."

    case result do
      {:ok, {:ok, "already"}} -> {:noreply, done(socket, ref, gone)}
      {:ok, {:error, why}} when why in [:gone, :not_found] -> {:noreply, done(socket, ref, gone)}
      {:ok, {:ok, "kept"}} -> {:noreply, done(socket, ref, kept(socket, ref, answer))}
      {:ok, {:ok, {:waits, answer}}} -> {:noreply, done(socket, ref, waits_words(answer))}
      {:ok, {:ok, "older"}} -> {:noreply, done(socket, ref, Home.remote_text("older", name))}
      {:ok, {:ok, _done}} -> {:noreply, done(socket, ref, Home.remote_text(decision, name))}
      {:ok, {:error, why}} -> {:noreply, refused(socket, ref, why, decision, name)}
      {:exit, _reason} -> {:noreply, refused(socket, ref, :timeout, decision, name)}
    end
  end

  # They moved on to another question meanwhile.
  def handle_async(_late, _result, socket), do: {:noreply, socket}

  defp open_at(socket, {hold, row}, n, from),
    do: socket |> assign(hold: hold, row: row, sent: nil, from: from) |> show(n)

  # Its machine is away, and the news that it is back asks again. Or it is up and did not send it.
  defp wait(%{assigns: %{row: row, hold: hold, n: n, tries: tries}} = socket, words) do
    there = LinkedPlace.state(row.data.instance)
    pause = Enum.at(LinkedPlace.pauses(), tries)
    socket = assign(socket, there: there, late: words)

    cond do
      there != :up ->
        socket

      pause ->
        send_update_after(__MODULE__, [id: @id, again: {hold.ref, n, tries + 1}], pause)
        assign(socket, :tries, tries + 1)

      true ->
        assign(socket, :shown, {:error, words})
    end
  end

  defp find(id) do
    case Enum.find(Remote.rows() ++ Remote.snoozed() ++ Remote.answered(), &(&1.id == id)) do
      %Row{data: %{hold: %Hold{} = hold}} = row ->
        {hold, row}

      nil ->
        with {:ok, _uuid} <- Ecto.UUID.cast(id),
             %Hold{} = hold <- Holds.get(id),
             do: {hold, nil},
             else: (_none -> nil)
    end
  end

  defp send_peer(
         %{assigns: %{row: %Row{data: data} = row, sent: sent}} = socket,
         decision,
         answer
       )
       when sent != :sending do
    late? = data.down and not KeptAnswers.keeps?(row, [decision: decision] ++ answer)

    if late? or decision not in Remote.offered(row) do
      socket
    else
      opts = [decision: decision, digest: data.digest] ++ answer
      kept = Words.kept(answer[:choice], answer[:note])
      key = {:decide, socket.assigns.hold.ref, data.instance, decision, kept}

      socket
      |> assign(:sent, :sending)
      |> start_async(key, fn ->
        KeptAnswers.answer(row, opts)
      end)
    end
  end

  defp send_peer(socket, _decision, _answer), do: socket

  defp kept(%{assigns: %{row: %Row{id: id}, hold: %Hold{ref: ref}}}, ref, answer),
    do: Shell.decision_flash(answer, %{row: id})

  defp kept(_socket, _ref, answer), do: chose(answer)

  defp done(socket, ref, words) do
    Shell.flash(:info, words)
    if match?(%Hold{ref: ^ref}, socket.assigns.hold), do: close(socket), else: socket
  end

  defp refused(socket, ref, why, decision, name) do
    words = Home.remote_refusal(why, decision, name)

    if match?(%Hold{ref: ^ref}, socket.assigns.hold) do
      assign(socket, :sent, words)
    else
      Shell.flash(:error, words)
      socket
    end
  end

  # Its thread is found while it waits, and draws the card again once it is answered.
  defp decide(%{assigns: %{hold: %Hold{id: id}}} = socket, answer, done) do
    keys = for {key, %{id: ^id}} <- Presence.pending_holds(:all), do: key
    result = answer.()
    with {:ok, hold} <- result, do: Enum.each(keys, &Thread.tell_hold(&1, hold))
    decided(socket, result, done)
  end

  defp decided(socket, {:ok, _hold}, done) do
    Shell.flash(:info, done)
    close(socket)
  end

  defp decided(socket, {:error, :decided}, _done) do
    Shell.flash(:error, "Already decided elsewhere. Nothing changed.")
    close(socket)
  end

  defp decided(socket, {:error, reason}, _done) do
    Shell.flash(:error, approval_failed(reason))
    socket
  end

  defp close(socket) do
    WidgetController.prune(:about)
    assign(socket, hold: nil, row: nil, item: nil, shown: nil, late: nil)
  end

  # A link stands on the card alone, as what is missing does, so the arrows pass them by.
  defp show(%{assigns: %{hold: hold}} = socket, n) do
    items = About.items(hold)

    places = for {item, i} <- Enum.with_index(items), About.opens?(item), do: i

    case Enum.find_index(places, &(&1 == n)) do
      at when is_integer(at) ->
        assign(socket,
          n: n,
          item: Enum.at(items, n),
          label: About.label(Enum.at(items, n), items),
          tries: 0,
          late: nil,
          now?: false,
          count: length(places),
          place: at + 1,
          before: if(at > 0, do: Enum.at(places, at - 1)),
          next: Enum.at(places, at + 1)
        )
        |> load()

      nil ->
        close(socket)
    end
  end

  defp load(%{assigns: %{item: %{"kind" => "gone"}, row: row, hold: hold, n: n}} = socket) do
    place = row && {row.data.instance, row.data[:thread][:slug]}

    socket
    |> loading()
    |> start_async({:load, hold.ref, n}, fn ->
      with {:ok, item} <- About.open(hold, n, place),
           do: {:opened, item, About.load(item, row && row.data.instance)}
    end)
  end

  defp load(%{assigns: %{row: nil} = now} = socket),
    do: assign(socket, :shown, shown(now, About.load(now.item, nil)))

  defp load(%{assigns: %{row: row, hold: hold, n: n, item: item}} = socket) do
    socket
    |> loading()
    |> start_async({:load, hold.ref, n}, fn -> About.load(item, row.data.instance) end)
  end

  defp loading(%{assigns: %{row: row}} = socket) do
    there = if row, do: LinkedPlace.state(row.data.instance), else: :up
    assign(socket, shown: :loading, there: there)
  end

  defp shown(_now, {:error, words}), do: {:error, words}
  defp shown(_now, {:ok, nil}), do: :image

  defp shown(%{hold: hold, n: n}, {:ok, %{kind: :markdown, text: text}}),
    do: {:markdown, Markdown.to_html(text, id: "about-prose-#{hold.ref}-#{n}", evidence: false)}

  defp shown(_now, {:ok, %{kind: :text, text: text}}), do: {:text, text}

  defp shown(%{hold: hold, n: n, item: item}, {:ok, part}) do
    id = "about-part-#{hold.ref}-#{n}"

    {:part,
     %{
       id: id,
       ref: %{id: id, source: nil},
       input: %{"kind" => item["kind"]},
       mode: "chart",
       validation: {:ok, part},
       widget_context: %{scope: :about, owner: hold.id || hold.ref, domain: nil}
     }}
  end

  defp place_icon("chart"), do: "hero-chart-bar"
  defp place_icon("html"), do: "hero-window"
  defp place_icon("image"), do: "hero-photo"
  defp place_icon(_text), do: "hero-document-text"

  defp image_href(item, row),
    do: Attachments.href(%{id: item["id"], mime: "image/", instance: row && row.data.instance})

  @impl Phoenix.LiveComponent
  def render(%{hold: nil} = assigns) do
    ~H"""
    <div id={@id} class="contents"></div>
    """
  end

  def render(assigns) do
    ~H"""
    <div id={@id} class="contents">
      <.sheet
        id="about-sheet"
        desk={:drawer}
        detents={[:large]}
        pad={false}
        search={false}
        role="dialog"
        aria-labelledby="about-name"
        trigger={~s([id="#{@from}"])}
        close={JS.push("close", target: @myself)}
        class="o-wide-drawer overscroll-x-contain"
      >
        <header class="flex shrink-0 flex-wrap items-center gap-x-2 gap-y-0 border-b border-line px-4 pt-1.5 pb-1.5 desk:flex-nowrap desk:gap-y-1 desk:pt-4 desk:pb-3">
          <h2
            id="about-name"
            class="min-w-0 flex-1 truncate text-body leading-body-sm font-semibold text-ink"
          >
            {@label}
          </h2>
          <.button id="about-sheet-reset" type="button" size="sm" intent={:tertiary} hidden>
            Reset
          </.button>
          <.image_actions
            :if={@shown == :image}
            id="about-sheet"
            src={image_href(@item, @row)}
            name={@item["name"]}
          />
          <div
            :if={@count > 1}
            id="about-nav"
            class="flex shrink-0 items-center gap-1 max-desk:order-last max-desk:basis-full max-desk:justify-center max-desk:gap-3"
          >
            <.icon_button
              id="about-before"
              icon="hero-chevron-left-mini"
              label="Previous"
              size="sm"
              disabled={@before == nil}
              phx-click="show"
              phx-value-n={@before}
              phx-target={@myself}
            />
            <span id="about-place" class="text-meta text-graphite tabular-nums">
              {@place} / {@count}
            </span>
            <.icon_button
              id="about-next"
              icon="hero-chevron-right-mini"
              label="Next"
              size="sm"
              disabled={@next == nil}
              phx-click="show"
              phx-value-n={@next}
              phx-target={@myself}
            />
          </div>
          <.icon_button
            id="about-close"
            icon="hero-x-mark"
            label="Close"
            phx-click="close"
            phx-target={@myself}
            class="-mr-2"
          />
        </header>
        <div
          id="about-body"
          phx-hook=".AboutGallery"
          data-kind={if @shown == :image, do: "image", else: "other"}
          data-place={@place}
          data-count={@count}
          class="min-h-0 min-w-0 flex-1 overflow-auto overscroll-contain p-3 desk:p-4"
        >
          <p
            :if={@now? and not match?({:error, _words}, @shown)}
            id="about-now"
            class="pb-3 text-meta text-graphite"
          >
            This is the file as it is now. It may have changed since the question.
          </p>
          <%= case @shown do %>
            <% :loading -> %>
              <LinkedPlace.place
                id="about-loading"
                name={@row && @row.data.instance}
                state={@there}
                icon={place_icon(@item["kind"])}
                width={@item["width"]}
                height={@item["height"]}
              >
                <.button
                  :if={@there != :up}
                  id="about-retry"
                  type="button"
                  size="sm"
                  phx-click="retry"
                  phx-target={@myself}
                >
                  Retry
                </.button>
              </LinkedPlace.place>
            <% {:error, words} -> %>
              <LinkedPlace.place
                id="about-gone"
                state={{:failed, words}}
                icon={place_icon(@item["kind"])}
                width={@item["width"]}
                height={@item["height"]}
              >
                <.button
                  :if={@row || About.gone?(@item)}
                  id="about-retry"
                  type="button"
                  size="sm"
                  phx-click="retry"
                  phx-target={@myself}
                >
                  Retry
                </.button>
              </LinkedPlace.place>
            <% :image -> %>
              <div
                id={"about-pan-#{@hold.ref}-#{@n}"}
                phx-hook="OnticWeb.ThreadComponents.ImageZoom"
                data-image={image_href(@item, @row)}
                data-image-name={@item["name"]}
                class="mx-auto w-fit max-w-full touch-manipulation overflow-auto overscroll-contain"
              >
                <img
                  id={"about-image-#{@hold.ref}-#{@n}"}
                  src={image_href(@item, @row)}
                  alt={@label}
                  width={@item["width"]}
                  height={@item["height"]}
                  style={LinkedPlace.size(@item["width"], @item["height"])}
                  draggable="false"
                  class="o-viewer-image block h-auto max-w-full cursor-zoom-in"
                />
              </div>
            <% {:markdown, html} -> %>
              <div
                id={"about-prose-#{@hold.ref}-#{@n}"}
                class="md-prose max-w-(--o-measure) text-body text-ink wrap-anywhere"
              >
                {Phoenix.HTML.raw(html)}
              </div>
            <% {:text, text} -> %>
              <pre
                id={"about-text-#{@hold.ref}-#{@n}"}
                class="font-mono text-code whitespace-pre-wrap text-ink wrap-anywhere"
                phx-no-format
              >{text}</pre>
            <% {:part, %{input: %{"kind" => "chart"}} = entry} -> %>
              <.live_component
                module={OnticWeb.SessionLive.Chart}
                id={"about-chart-#{@hold.ref}-#{@n}"}
                entry={entry}
              />
            <% {:part, entry} -> %>
              <PartComponents.part entry={entry} reader />
          <% end %>
        </div>
        <footer
          :if={Hold.asking?(@hold)}
          id="about-answer"
          data-own-words
          class="grid max-h-sheet-foot overflow-y-auto overscroll-contain shrink-0 gap-2 border-t border-line px-4 pt-3 pb-safe-sheet desk:pb-4"
        >
          <%= if @hold.kind == :decision_ask do %>
            <.agent_words
              id="about-question"
              text={About.words(@hold.payload["question"], @hold) || ""}
              from={@hold.instance}
              class="max-h-32 overflow-y-auto text-body-sm text-ink"
            />
            <.pinned_choices
              :if={@row}
              row={@row}
              decision={@sent}
              down={@row.data.down}
              keeps
              within="about-"
              events_to={@myself}
            />
            <.pinned_choices
              :if={!@row}
              entry={%{hold: @hold, prefix: "about-"}}
              events_to={@myself}
            />
          <% else %>
            <.button id="about-back" type="button" phx-click="close" phx-target={@myself}>
              Back to the question
            </.button>
          <% end %>
        </footer>
        <script :type={Phoenix.LiveView.ColocatedHook} name=".AboutGallery">
          import {attachAboutGallery} from "@/js/image_gallery.js"

          export default {
            mounted() { this.gallery = attachAboutGallery(this.el) },
            updated() { this.gallery?.sync() },
            destroyed() { this.gallery?.destroy() }
          }
        </script>
      </.sheet>
    </div>
    """
  end
end
