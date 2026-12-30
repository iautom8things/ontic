defmodule OnticWeb.Components.CardChat do
  @moduledoc """
  Questions about a waiting card, asked and answered on the card (ontic.attention.card_chat).
  An answer decides nothing (`Ontic.Cards.Asks`).

  `card_chat/1` stands in every card between what it says and its buttons, outside of
  `data-own-words`. So what they type here goes with no decision, and has a draft, a paste and a
  Cmd+Enter of its own. It takes no pictures, since the model could not see them.

  It draws the same on Home, in the dialog of a count and beside a thread. A page passes the card
  as `chat`, from `for_row/1` or `for_hold/2`, and handles nothing: the component asks, waits for
  the answer and follows what other pages ask, of a linked machine's card through that machine.
  """
  use OnticWeb, :live_component

  import OnticWeb.Components.HoldWords, only: [agent_words: 1]
  import OnticWeb.Components.Marks, only: [harness_text: 1]

  alias Ontic.Attention.Row
  alias Ontic.Cards.{Ask, Asks, Place}
  alias Ontic.Fleet.Remote
  alias Ontic.Harness.Models
  alias Ontic.Holds.Hold
  alias Ontic.Stamp
  alias OnticWeb.ThreadLive.{Delivery, Thread}

  # How often a linked machine is asked for an answer that is on its way.
  @poll_ms 2_000
  # A held patch can be approved this long (ontic.runtime.floor).
  @patch_s 600

  @type chat :: %{
          card: String.t(),
          kind: atom(),
          name: String.t() | nil,
          remote: Row.t() | nil,
          talks?: boolean(),
          note: String.t() | nil,
          until: DateTime.t() | nil
        }

  @doc "What `card_chat/1` needs to know of a waiting row, or nil for one that takes no question."
  @spec for_row(Row.t()) :: chat() | nil
  def for_row(%Row{source: :peer, data: %{asks?: true} = data} = row) do
    if row.kind in Asks.kinds() and data[:blind?] != true,
      do: chat(row, data[:hold], row, match?(%{slug: "" <> _}, data[:thread]))
  end

  def for_row(%Row{source: :peer}), do: nil

  def for_row(%Row{kind: kind, data: data} = row) do
    if kind in Asks.kinds(), do: chat(row, data[:hold], nil, is_binary(data[:path]))
  end

  @doc "The same for a `hold` that a thread draws. `name` is who raised it."
  @spec for_hold(Hold.t(), String.t() | nil) :: chat() | nil
  def for_hold(%Hold{} = hold, name) do
    kind = if hold.kind == :tool, do: :tool_hold, else: hold.kind
    row = %{id: Row.hold_id(hold), kind: kind, who: %{name: name}}
    if kind in Asks.kinds(), do: chat(row, hold, nil, is_binary(hold.session_id))
  end

  defp chat(row, hold, remote, talks?) do
    %{
      card: row.id,
      kind: row.kind,
      name: row.who[:name],
      remote: remote,
      talks?: talks?,
      note: hold && "ontic:draft:answer:#{if remote, do: row.id, else: hold.id}",
      until:
        if(match?(%Hold{tool: "patch.apply"}, hold), do: DateTime.add(hold.inserted_at, @patch_s))
    }
  end

  attr :id, :string, required: true, doc: "the card's id"
  attr :chat, :map, default: nil, doc: "from for_row/1 or for_hold/2, nil for a card without one"
  attr :class, :any, default: nil

  def card_chat(assigns) do
    ~H"""
    <.live_component
      :if={@chat}
      module={__MODULE__}
      id={@id <> "-chat"}
      chat={@chat}
      class={@class}
    />
    """
  end

  @impl Phoenix.LiveComponent
  def mount(socket) do
    {:ok,
     assign(socket,
       open?: false,
       asks: [],
       loaded?: false,
       off: nil,
       pick: nil,
       problem: nil,
       sent: nil,
       busy: nil,
       went: {0, nil}
     )}
  end

  @impl Phoenix.LiveComponent
  def update(%{changed: true}, socket), do: {:ok, read(socket)}

  def update(assigns, socket) do
    socket = assign(socket, assigns)

    # What was asked here before shows on the closed card. A linked machine is asked on opening.
    if socket.assigns.loaded? or socket.assigns.chat.remote,
      do: {:ok, socket},
      else: {:ok, assign(socket, loaded?: true, asks: Asks.list(socket.assigns.chat.card))}
  end

  @impl Phoenix.LiveComponent
  def handle_event("open", _params, socket),
    do: {:noreply, socket |> assign(open?: true, off: off(socket.assigns.chat)) |> follow()}

  def handle_event("shut", _params, socket),
    do:
      {:noreply, socket |> cancel_async(:follow) |> assign(open?: false, problem: nil, sent: nil)}

  def handle_event("ask", %{"question" => question} = params, socket),
    do: {:noreply, act(socket, {:ask, question, params["domain"]})}

  def handle_event("send", %{"question" => text}, socket),
    do: {:noreply, act(socket, {:send, text})}

  def handle_event("stop", _params, socket), do: {:noreply, act(socket, :stop)}

  @impl Phoenix.LiveComponent
  def handle_async(:follow, {:ok, {:ok, asks}}, socket),
    do: {:noreply, socket |> assign(asks: asks, problem: nil) |> follow()}

  def handle_async(:follow, {:ok, {:error, words}}, socket),
    do: {:noreply, assign(socket, problem: words)}

  def handle_async(:follow, {:exit, _reason}, socket), do: {:noreply, socket}

  def handle_async({:act, act}, {:ok, {result, asks}}, socket) do
    # Without the questions as they are now, the next look asks for them.
    socket = if asks, do: assign(socket, asks: asks), else: assign(socket, loaded?: false)
    {:noreply, socket |> assign(busy: nil) |> done(act, result) |> follow()}
  end

  def handle_async({:act, act}, {:exit, _reason}, socket) do
    words = words(:timeout, socket.assigns.chat.remote)
    {:noreply, socket |> assign(busy: nil) |> done(act, {:error, words})}
  end

  # A linked machine can take seconds to answer, so it is asked off the page's process. The button
  # says so meanwhile, and a second tap does nothing.
  defp act(%{assigns: %{busy: busy}} = socket, _act) when busy != nil, do: socket

  defp act(%{assigns: %{chat: %{remote: nil} = chat}} = socket, act),
    do: socket |> done(act, run(chat, act)) |> read()

  defp act(%{assigns: %{chat: %{remote: row} = chat}} = socket, act) do
    busy = if is_tuple(act), do: elem(act, 0), else: act

    socket
    |> assign(busy: busy, problem: nil, sent: nil)
    |> start_async({:act, act}, fn -> {run(chat, act), remote_asks(row)} end)
  end

  defp run(chat, {:ask, question, domain}), do: ask(chat, question, domain)
  defp run(chat, {:send, text}), do: tell(chat, String.trim(text))
  defp run(%{remote: nil, card: card}, :stop), do: Asks.stop(card)

  defp run(%{remote: row}, :stop),
    do: with({:error, why} <- Remote.stop_card_ask(row), do: {:error, words(why, row)})

  defp done(socket, _act, {:error, words}), do: assign(socket, problem: words, sent: nil)
  defp done(socket, _act, {:pick, domains}), do: assign(socket, pick: domains, problem: nil)
  defp done(socket, :stop, _stopped), do: assign(socket, problem: nil)

  defp done(socket, {:ask, question, _domain}, :ok),
    do: socket |> assign(pick: nil, problem: nil, sent: nil) |> went(question)

  defp done(socket, {:send, text}, :ok),
    do: socket |> assign(problem: nil, sent: sent(socket.assigns.chat)) |> went(text)

  # The browser lets go of the words once it reads here that they went, and not before.
  defp went(%{assigns: %{went: {n, _before}}} = socket, words),
    do: assign(socket, went: {n + 1, words})

  ## The questions

  # A question can run on a login of the card's own domain alone, and a card says when there is none.
  defp off(%{remote: nil, card: card}) do
    with %Row{} = row <- Asks.waiting(card),
         {:error, words} <- Place.of(row),
         do: words,
         else: (_ -> nil)
  end

  defp off(_remote), do: nil

  defp ask(%{remote: nil, card: card}, question, domain) do
    domain = Enum.find([:work, :personal], &(to_string(&1) == domain))

    with %Row{} = row <- Asks.waiting(card),
         {:ok, _ask} <- Asks.ask(row, question, domain: domain) do
      :ok
    else
      nil -> {:error, "This card no longer waits."}
      other -> other
    end
  end

  defp ask(%{remote: row}, question, domain) do
    case Remote.ask_card(row, question, domain) do
      {:ok, _ask} -> :ok
      {:pick, domains} -> {:pick, domains}
      {:error, reason} -> {:error, words(reason, row)}
    end
  end

  defp words({:refused, text}, _row) when is_binary(text), do: text
  defp words(:gone, _row), do: "This card no longer waits."
  defp words(:timeout, row), do: "#{row.data.instance} did not answer in time."
  defp words(_away, row), do: "#{row.data.instance} is out of reach. Ask again once it is back."

  defp read(%{assigns: %{chat: %{card: card}}} = socket),
    do: assign(socket, asks: Asks.list(card))

  defp remote_asks(row) do
    case Remote.card_asks(row) do
      {:ok, %{"asks" => asks}} -> Enum.map(asks, &remote_ask/1)
      _away -> nil
    end
  end

  # Hears of changes while the questions are open, here in a process of the component, so no page
  # has to know of it. The process only listens and the component reads, so one that is stopped
  # never holds a connection to the database.
  defp follow(%{assigns: %{open?: false}} = socket), do: socket

  defp follow(%{assigns: %{chat: %{remote: nil, card: card}, myself: myself}} = socket) do
    view = self()

    if connected?(socket),
      do: start_async(socket, :follow, fn -> listen(view, myself, card) end),
      else: socket
  end

  # A linked machine is asked once on opening, and then only while an answer is on its way.
  defp follow(%{assigns: %{chat: %{remote: row}, asks: asks, loaded?: loaded?}} = socket) do
    if connected?(socket) and (not loaded? or thinking?(asks)) do
      socket
      |> assign(loaded?: true)
      |> cancel_async(:follow)
      |> start_async(:follow, fn -> poll(row, loaded?) end)
    else
      socket
    end
  end

  defp listen(view, myself, card) do
    Phoenix.PubSub.subscribe(Ontic.PubSub, Asks.topic(card))
    changed(view, myself, card)
  end

  # Once at the start too, for a change before it listened.
  defp changed(view, myself, card) do
    send_update(view, myself, changed: true)
    receive(do: ({:card_asks, ^card} -> changed(view, myself, card)))
  end

  defp poll(row, later?) do
    if later?, do: Process.sleep(@poll_ms)

    case Remote.card_asks(row) do
      {:ok, %{"asks" => asks}} -> {:ok, Enum.map(asks, &remote_ask/1)}
      {:ok, _other} -> {:error, words(:offline, row)}
      {:error, reason} -> {:error, words(reason, row)}
    end
  end

  defp remote_ask(ask) do
    %Ask{
      id: ask["id"],
      n: ask["n"],
      question: text(ask["question"]) || "",
      reply: text(ask["reply"]),
      reads: Enum.filter(List.wrap(ask["reads"]), &is_binary/1),
      status: Enum.find([:thinking, :done, :failed, :stopped], &(to_string(&1) == ask["status"])),
      error: text(ask["error"]),
      harness: Enum.find([:claude, :codex], &(to_string(&1) == ask["harness"])),
      model: text(ask["model"])
    }
  end

  defp text(text) when is_binary(text), do: text
  defp text(_none), do: nil

  defp thinking?(asks), do: Enum.any?(asks, &(&1.status == :thinking))

  ## A message to the agent

  defp tell(_chat, ""), do: {:error, "Write something first."}

  defp tell(%{remote: nil, card: card}, text) do
    with %Row{data: %{path: "/chat/" <> slug}} <- Asks.waiting(card),
         %Thread{} = thread <- Thread.load(slug),
         {:ok, _outcome, _session} <- Delivery.send(thread, Ecto.UUID.generate(), text) do
      :ok
    else
      {:error, words} -> {:error, words}
      _none -> {:error, "Its thread is gone. Nothing was sent."}
    end
  end

  defp tell(%{remote: %Row{data: %{instance: instance, thread: %{slug: slug}}} = row}, text) do
    body = %{"text" => text, "message_id" => Ecto.UUID.generate()}

    case Remote.thread_action(instance, slug, :send, body) do
      {:ok, _took} -> :ok
      {:error, {:closed, words}} -> {:error, words}
      {:error, reason} -> {:error, words(reason, row)}
    end
  end

  defp sent(%{kind: kind, name: name}) when kind in [:ask, :question],
    do: "Sent. #{name || "The agent"} reads it after you decide."

  defp sent(%{name: name}), do: "Sent to #{agent(name)}."

  # A worker's name starts with The, which stands inside a sentence here.
  defp agent("The " <> rest), do: "the " <> rest
  defp agent(name), do: name || "the agent"

  ## The words

  @impl Phoenix.LiveComponent
  def render(assigns) do
    assigns =
      assign(assigns,
        thinking?: thinking?(assigns.asks),
        answers: Enum.count(assigns.asks, &(&1.status == :done)),
        last: List.last(assigns.asks)
      )

    ~H"""
    <section
      id={@id}
      data-card-chat
      data-open={to_string(@open?)}
      aria-label="Questions about this card"
      class={[
        "o-card-chat min-w-0 border-line-strong data-[open=true]:border-y data-[open=true]:bg-canvas",
        @class
      ]}
    >
      <.button
        :if={!@open?}
        id={@id <> "-open"}
        type="button"
        intent={:tertiary}
        size="sm"
        aria-expanded="false"
        phx-click={JS.push("open", target: @myself) |> JS.focus(to: "##{@id}-field")}
        phx-target={@myself}
        class="mx-2 my-1"
      >
        <.icon name="hero-chat-bubble-left-ellipsis-mini" class="size-4" />
        <span>Ask about this</span>
        <span :if={state(@asks, @answers)} id={@id <> "-state"} class="font-normal text-graphite">
          {state(@asks, @answers)}
        </span>
      </.button>
      <div
        :if={@open?}
        id={@id <> "-talk"}
        phx-hook=".CardChat"
        phx-target={@myself}
        data-draft={"ontic:draft:ask:" <> @chat.card}
        data-busy={@busy}
        data-went-n={elem(@went, 0)}
        data-went={elem(@went, 1)}
        data-note={@chat.note}
        data-failed={@last && @last.status in [:failed, :stopped] && @last.id}
        data-state={@last && "#{@last.n} #{@last.status}"}
        data-again={@last && @last.status in [:failed, :stopped] && @last.question}
        class="grid min-w-0 grid-cols-1 gap-3 px-4 py-3"
      >
        <div class="flex items-center justify-between gap-2">
          <h3 class="text-body-sm font-semibold text-ink">Ask about this</h3>
          <.icon_button
            id={@id <> "-shut"}
            icon="hero-chevron-up-mini"
            label="Hide the questions"
            size="sm"
            phx-click="shut"
            phx-target={@myself}
            class="-mr-2"
          />
        </div>
        <ol :if={@asks != []} id={@id <> "-asks"} class="grid min-w-0 gap-4">
          <li
            :for={ask <- @asks}
            id={"#{@id}-ask-#{ask.n}"}
            data-status={ask.status}
            class="grid min-w-0 gap-2"
          >
            <p
              class="max-w-(--o-layout-bubble) justify-self-end rounded-bubble rounded-br-tail bg-bubble px-3 py-2 text-body-sm whitespace-pre-wrap text-on-bubble wrap-anywhere"
              phx-no-format
            >{ask.question}</p>
            <.answer id={"#{@id}-ask-#{ask.n}"} ask={ask} note={@chat.note} target={@myself} />
          </li>
        </ol>
        <p :if={@off} id={@id <> "-off"} class="text-meta text-ink-2">{@off}</p>
        <div :if={!@off} data-write class="grid min-w-0 scroll-my-3 gap-2 max-desk:scroll-mb-20!">
          <div id={@id <> "-write"} phx-update="ignore" class="grid min-w-0 gap-2">
            <.input
              bare
              type="textarea"
              rows="1"
              class="max-h-32"
              id={@id <> "-field"}
              name="question"
              value=""
              placeholder="Ask about this"
              aria-label="Your question about this card"
              autocomplete="off"
            />
            <p data-problem role="alert" class="text-meta text-ink empty:hidden"></p>
          </div>
          <div :if={@pick} id={@id <> "-pick"} class="flex flex-wrap items-center gap-2">
            <p class="text-meta text-ink">
              Is this card work or personal? A login of that kind answers.
            </p>
            <.button
              :for={domain <- @pick}
              id={"#{@id}-pick-#{domain}"}
              type="button"
              size="sm"
              data-ask={domain}
              disabled={@busy != nil}
            >
              {domain |> to_string() |> String.capitalize()}
            </.button>
          </div>
          <p :if={@problem} id={@id <> "-problem"} role="alert" class="text-meta text-ink">
            {@problem}
          </p>
          <p :if={@sent} id={@id <> "-sent"} role="status" class="text-meta text-ink-2">{@sent}</p>
          <div class="flex flex-wrap items-center justify-end gap-2">
            <p
              :if={clock(@chat)}
              id={@id <> "-clock"}
              class="min-w-0 grow basis-60 text-meta text-graphite"
            >
              {clock(@chat)}
            </p>
            <.button
              :if={@chat.talks?}
              id={@id <> "-send"}
              type="button"
              size="sm"
              intent={:tertiary}
              data-send
              disabled={@busy != nil}
              class="max-w-full"
            >
              <.spinner :if={@busy == :send} />
              <span class="truncate">
                {if @busy == :send, do: "Sending", else: "Send to #{agent(@chat.name)}"}
              </span>
            </.button>
            <.button
              :if={!@thinking?}
              id={@id <> "-ask"}
              type="button"
              size="sm"
              intent={:secondary}
              data-ask
              disabled={@busy != nil}
            >
              <.spinner :if={@busy == :ask} />
              {if @busy == :ask, do: "Asking", else: "Ask"}
            </.button>
            <.button
              :if={@thinking?}
              id={@id <> "-stop"}
              type="button"
              size="sm"
              intent={:secondary}
              phx-click="stop"
              phx-target={@myself}
              disabled={@busy != nil}
            >
              <.spinner :if={@busy == :stop} />
              {if @busy == :stop, do: "Stopping", else: "Stop"}
            </.button>
          </div>
        </div>
        <script :type={Phoenix.LiveView.ColocatedHook} name=".CardChat">
          import {dropDraft, readDraft, typeDraft} from "@/js/stored_drafts.js"

          export default {
            mounted() {
              this.off = new AbortController()
              this.failed = this.el.dataset.failed
              const on = (type, run) => this.el.addEventListener(type, run, {signal: this.off.signal})
              const field = this.field()
              if (field) field.value = readDraft(this.el.dataset.draft)?.text || ""
              this.letGo()
              on("input", e => {
                if (e.target !== this.field()) return
                this.problem()
                this.keep()
              })
              on("keydown", e => {
                if (e.target !== this.field() || e.isComposing) return
                if (e.key === "Enter" && (e.metaKey || e.ctrlKey)) {
                  e.preventDefault()
                  e.stopPropagation()
                  if (this.el.querySelector("[data-ask='']")) this.push("ask")
                }
              })
              this.inReach()
              on("click", e => {
                const ask = e.target.closest("[data-ask]")
                if (ask) return this.push("ask", ask.dataset.ask ? {domain: ask.dataset.ask} : {})
                if (e.target.closest("[data-send]")) return this.push("send")
                const note = e.target.closest("[data-note-from]")
                if (note) this.note(document.getElementById(note.dataset.noteFrom))
              })
              // The model sees no picture, and none of it may land on the card around.
              const files = e => {
                const moved = e.clipboardData || e.dataTransfer
                if (![...(moved?.types || [])].includes("Files") || e.clipboardData?.getData("text/plain")) return
                e.preventDefault()
                e.stopPropagation()
                if (e.type !== "dragover") this.problem("A question takes words alone. A picture can go with your note.")
              }
              for (const type of ["paste", "dragover", "drop"]) on(type, files)
            },
            // A question that found no answer comes back, unless they typed another meanwhile.
            updated() {
              const {failed, again, state} = this.el.dataset
              if (state !== this.state) this.inReach()
              this.letGo()
              if (failed && failed !== this.failed && this.field() && !this.field().value) {
                this.field().value = again
                this.keep()
              }
              this.failed = failed
            },
            destroyed() { this.off.abort() },
            // Words that went leave the field, also when it was shut meanwhile. Others stay.
            letGo() {
              const {wentN, went, failed, again} = this.el.dataset
              if (wentN === this.wentN) return
              const first = this.wentN === undefined
              this.wentN = wentN
              if (first && failed && again === went) return
              if (this.field()?.value !== went) return
              this.field().value = ""
              this.keep()
            },
            // A new line pushes the field out of a card that scrolls. The newest words come first.
            inReach() {
              this.state = this.el.dataset.state
              this.el.querySelector("[data-write]")?.scrollIntoView({block: "nearest"})
            },
            field() { return this.el.querySelector("textarea[name=question]") },
            problem(words) {
              const line = this.el.querySelector("[data-problem]")
              if (line) line.textContent = words || ""
            },
            keep() {
              const text = this.field().value
              if (text.trim()) typeDraft(this.el.dataset.draft, {text})
              else dropDraft(this.el.dataset.draft)
            },
            push(event, more = {}) {
              const question = this.field().value
              if (!question.trim()) return this.field().focus()
              if (this.busy || this.el.dataset.busy) return
              this.busy = true
              this.pushEventTo(this.el, event, {question, ...more}).finally(() => { this.busy = false })
            },
            // Their note takes the answer's words, and they decide whether it goes.
            note(from) {
              const words = document.querySelector(`.o-own-words[data-draft="${CSS.escape(this.el.dataset.note)}"] textarea`)
              if (!words || !from) return
              words.value = [words.value.trim(), from.innerText.trim()].filter(Boolean).join("\n\n")
              words.dispatchEvent(new Event("input", {bubbles: true}))
              words.focus()
            },
          }
        </script>
      </div>
    </section>
    """
  end

  attr :id, :string, required: true
  attr :ask, Ask, required: true
  attr :note, :string, required: true
  attr :target, :any, required: true

  defp answer(%{ask: %{status: :thinking}} = assigns) do
    ~H"""
    <p id={@id <> "-thinking"} role="status" class="flex items-center gap-2 text-meta text-graphite">
      <span
        class="o-live-dot size-2 shrink-0 rounded-round bg-live shadow-glow-live"
        aria-hidden="true"
      >
      </span>
      Thinking…
    </p>
    """
  end

  defp answer(%{ask: %{status: :done}} = assigns) do
    ~H"""
    <.agent_words id={@id <> "-reply"} text={@ask.reply || ""} />
    <div class="flex flex-wrap items-center gap-x-2 gap-y-1 text-meta text-graphite">
      <span>{by(@ask)}</span>
      <.disclosure_button
        :if={@ask.reads != []}
        id={@id <> "-reads-toggle"}
        controls={@id <> "-reads"}
        show={"What was read (#{length(@ask.reads)})"}
        hide="Hide what was read"
      />
      <.button
        :if={@note}
        id={@id <> "-note"}
        type="button"
        size="xs"
        intent={:tertiary}
        data-note-from={@id <> "-reply"}
      >
        Put this in my note
      </.button>
    </div>
    <ul
      :if={@ask.reads != []}
      id={@id <> "-reads"}
      hidden
      class="grid gap-0.5 text-meta text-graphite"
    >
      <li :for={read <- @ask.reads} class="wrap-anywhere">{read}</li>
    </ul>
    """
  end

  defp answer(%{ask: %{status: :stopped}} = assigns) do
    ~H"""
    <p class="text-meta text-graphite">Stopped.</p>
    """
  end

  defp answer(%{ask: ask} = assigns) do
    [first | rest] = String.split(ask.error || "This question found no answer.", "\n", parts: 2)
    assigns = assign(assigns, first: first, rest: List.first(rest))

    ~H"""
    <div id={@id <> "-failed"} class="grid gap-0.5">
      <p class="text-body-sm text-ink">{@first}</p>
      <p :if={@rest} class="text-caption text-graphite wrap-anywhere">{@rest}</p>
    </div>
    """
  end

  defp by(%Ask{harness: nil}), do: "Answered"
  defp by(%Ask{harness: harness, model: nil}), do: harness_text(harness)

  defp by(%Ask{harness: harness, model: model}),
    do: "#{harness_text(harness)} · #{Models.short(model)}"

  defp state([], _answers), do: nil

  defp state(asks, answers) do
    case List.last(asks).status do
      :thinking -> "Thinking…"
      :failed -> "Could not answer"
      _other when answers == 1 -> "1 answer"
      _other when answers > 1 -> "#{answers} answers"
      _none -> nil
    end
  end

  # What runs out while they ask.
  defp clock(%{until: %DateTime{} = until}), do: "This can be approved until #{Stamp.at(until)}."

  defp clock(%{kind: kind, name: name}) when kind in [:ask, :question],
    do: "#{name || "The agent"} is waiting for this. Asking here does not stop its clock."

  defp clock(_chat), do: nil
end
