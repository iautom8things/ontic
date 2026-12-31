defmodule OnticWeb.Components.CardChat do
  @moduledoc """
  Questions about a waiting card, asked and answered on the card (ontic.attention.card_chat).
  An answer decides nothing (`Ontic.Cards.Asks`).

  `card_chat/1` stands in every card between what it says and its buttons, outside of
  `data-own-words`. So what they type here goes with no decision, and has a draft, a paste and a
  Cmd+Enter of its own. It takes no pictures, since the model could not see them.

  A draft has one field, the one with its buttons (`ask_buttons/1`), since what they write there is
  a question, a change or a note. This component then draws the questions and answers alone, and an
  answer can change the text (ontic.attention.draft_asks).

  It draws the same on Home, in the dialog of a count and beside a thread. A page passes the card
  as `chat`, from `for_row/1` or `for_hold/2`, and handles nothing: the component asks, waits for
  the answer and follows what other pages ask, of a linked machine's card through that machine.
  When that machine has no login for the card and this one has, the questions stay here
  (ontic.attention.linked_card_asks).
  """
  use OnticWeb, :live_component

  import OnticWeb.Components.HoldWords, only: [agent_words: 1]
  import OnticWeb.Components.Marks, only: [harness_text: 1]

  alias Ontic.Attention
  alias Ontic.Attention.Row
  alias Ontic.Cards.{Ask, Asks, Place}
  alias Ontic.Fleet.Remote
  alias Ontic.Harness.Models
  alias Ontic.Holds.{Draft, Hold}
  alias Ontic.Stamp
  alias OnticWeb.Components.{CardAskButtons, DraftText}
  alias OnticWeb.Live.Shell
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
          # The linked machine that answers, nil when this one does.
          there: Row.t() | nil,
          row: Row.t(),
          off: String.t() | nil,
          talks?: boolean(),
          note: String.t() | nil,
          until: DateTime.t() | nil,
          draft: %{ref: String.t(), revision: integer(), texts: map(), changes?: boolean()} | nil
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

    row = %Row{
      id: Row.hold_id(hold),
      group: :decide,
      kind: kind,
      source: :ontic,
      title: "",
      who: %{name: name},
      data: %{hold: hold}
    }

    if kind in Asks.kinds(), do: chat(row, hold, nil, is_binary(hold.session_id))
  end

  defp chat(row, hold, remote, talks?) do
    %{
      card: row.id,
      kind: row.kind,
      name: row.who[:name],
      remote: remote,
      there: remote,
      row: row,
      off: remote && named(remote.data[:asks_off], remote),
      from: remote && remote.data[:instance],
      talks?: talks?,
      note: hold && "ontic:draft:answer:#{if remote, do: row.id, else: hold.id}",
      until:
        if(match?(%Hold{tool: "patch.apply"}, hold), do: DateTime.add(hold.inserted_at, @patch_s)),
      draft: draft(hold, remote)
    }
  end

  # The draft as this page draws it, and whether an answer can change its text.
  defp draft(%Hold{kind: :draft} = hold, remote) do
    changes? =
      case remote do
        nil -> Draft.edits?(hold)
        %Row{data: data} -> data[:draft_asks?] == true and data[:signoff][:edits?] == true
      end

    %{ref: hold.ref, revision: hold.revision, texts: Draft.texts(hold), changes?: changes?}
  end

  defp draft(_hold, _remote), do: nil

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

  attr :id, :string, required: true, doc: "the card's id"
  attr :chat, :map, required: true

  @doc """
  Ask and Send to the agent, under the one field of a draft. They show while there are words, and
  `card_chat/1`, which stands beside this band in the card, takes their taps.
  """
  def ask_buttons(assigns) do
    ~H"""
    <.live_component module={CardAskButtons} id={@id <> "-ask-buttons"} card={@id} chat={@chat} />
    """
  end

  @doc """
  Why nobody may answer a question about each of these chats, by card. A card of this machine is
  looked at here, all of a page in one go. A linked machine said it with its card, and then a
  login of this machine may still answer.
  """
  @spec off([chat()]) :: %{String.t() => String.t() | nil}
  def off(chats) do
    {here, linked} = Enum.split_with(chats, &(&1.remote == nil))

    answers =
      Place.answers(for %{off: "" <> _} = chat <- linked, domain = domain(chat), do: domain)

    here = here |> Enum.map(& &1.row) |> Place.nobody()

    here = Map.new(here, fn {card, {why, _domain}} -> {card, why} end)
    Map.merge(here, Map.new(linked, &{&1.card, if(domain(&1) not in answers, do: &1.off)}))
  end

  defp domain(%{remote: %Row{data: data}}), do: data[:asks_domain]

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

  # The cards of a page come together, so they are looked at together.
  @impl Phoenix.LiveComponent
  def update_many(all) do
    why =
      off(
        for {%{chat: chat}, %{assigns: now}} <- all,
            chat.remote != nil or not is_map_key(now, :chat),
            do: chat
      )

    for {assigns, socket} <- all do
      {assigns, socket} =
        case assigns do
          %{chat: %{remote: remote, card: card} = chat}
          when remote != nil or is_map_key(why, card) ->
            {%{assigns | chat: answered(chat, why[card])}, assign(socket, off: why[card])}

          _known ->
            {assigns, socket}
        end

      {:ok, socket} = change(assigns, socket)
      socket
    end
  end

  # Its own machine has no login for it and this one has, so the questions are asked and kept here.
  defp answered(%{off: "" <> _} = chat, nil), do: %{chat | there: nil}
  defp answered(chat, _why), do: %{chat | there: chat.remote}

  defp change(%{changed: true}, socket) do
    %{assigns: %{chat: chat, asks: asks}} = socket = read(socket)

    if chat.draft && !thinking?(asks),
      do: {:ok, cancel_async(socket, :follow)},
      else: {:ok, socket}
  end

  defp change(assigns, socket) do
    had = socket.assigns[:chat]
    socket = assign(socket, assigns)

    # What was asked here before shows on the closed card. A linked machine is asked on opening.
    # A draft has no field to open here, so what was asked about it is open from the start.
    case socket.assigns do
      # An answer that another page asked for made this version.
      %{loaded?: true, chat: %{there: nil, draft: %{revision: now}}}
      when now != had.draft.revision ->
        {:ok, read(socket)}

      %{loaded?: true} ->
        {:ok, socket}

      %{chat: %{there: nil, draft: nil}} ->
        {:ok, socket |> assign(loaded?: true) |> read()}

      %{chat: %{there: nil}} ->
        {:ok, socket |> assign(loaded?: true) |> read() |> open()}

      %{chat: %{draft: %{}}} ->
        {:ok, open(socket)}

      _linked ->
        {:ok, socket}
    end
  end

  defp open(socket), do: socket |> assign(open?: true) |> follow()

  @impl Phoenix.LiveComponent
  def handle_event("open", _params, %{assigns: %{chat: chat}} = socket) do
    off = off([chat])[chat.card]
    {:noreply, socket |> assign(off: off, chat: answered(chat, off)) |> open()}
  end

  def handle_event("shut", _params, socket),
    do:
      {:noreply, socket |> cancel_async(:follow) |> assign(open?: false, problem: nil, sent: nil)}

  def handle_event("ask", %{"question" => question} = params, socket),
    do: {:noreply, act(socket, {:ask, question, params["domain"]})}

  def handle_event("send", %{"question" => text}, socket),
    do: {:noreply, act(socket, {:send, text})}

  def handle_event("stop", _params, socket), do: {:noreply, act(socket, :stop)}

  # The text an answer suggests, saved as an edit by hand is: over the version they see.
  def handle_event("use", %{"n" => n, "revision" => seen}, socket) do
    case Enum.find(socket.assigns.asks, &(to_string(&1.n) == n)) do
      %Ask{changes: %{} = changes} ->
        {:noreply, act(socket, {:use, changes, String.to_integer(seen)})}

      _gone ->
        {:noreply, socket}
    end
  end

  @impl Phoenix.LiveComponent
  def handle_async(:follow, {:ok, {:ok, asks}}, socket),
    do: {:noreply, socket |> assign(asks: asks, problem: nil) |> follow()}

  # A draft is asked for its questions unbidden, so it says only what they wait for.
  def handle_async(:follow, {:ok, {:error, words}}, socket) do
    if socket.assigns.chat.draft && !thinking?(socket.assigns.asks),
      do: {:noreply, socket},
      else: {:noreply, assign(socket, problem: words)}
  end

  def handle_async(:follow, {:exit, _reason}, socket), do: {:noreply, socket}

  def handle_async({:act, act}, {:ok, {result, asks}}, socket) do
    # Without the questions as they are now, the next look asks for them.
    socket = if asks, do: assign(socket, asks: asks), else: assign(socket, loaded?: false)
    {:noreply, socket |> assign(busy: nil) |> done(act, result) |> follow()}
  end

  def handle_async({:act, act}, {:exit, _reason}, socket) do
    remote = socket.assigns.chat.remote
    words = if remote, do: words(:timeout, remote), else: "That did not finish. Try again."
    {:noreply, socket |> assign(busy: nil) |> done(act, {:error, words})}
  end

  # A linked machine can take seconds to answer, so it is asked off the page's process. The button
  # says so meanwhile, and a second tap does nothing.
  defp act(%{assigns: %{busy: busy}} = socket, _act) when busy != nil, do: socket

  # mcpd has to give back the draft's card first, which can take seconds here too.
  defp act(%{assigns: %{chat: chat}} = socket, {:use, _changes, _seen} = act) do
    actor = Shell.actor()

    socket
    |> assign(busy: :use, problem: nil, sent: nil)
    |> start_async({:act, act}, fn -> {take(chat, act, actor), asks(chat)} end)
  end

  defp act(%{assigns: %{chat: %{remote: remote, there: nil} = chat}} = socket, act)
       when remote == nil or act == :stop or elem(act, 0) != :send,
       do: socket |> done(act, run(chat, act)) |> read() |> follow()

  defp act(%{assigns: %{chat: chat}} = socket, act) do
    busy = if is_tuple(act), do: elem(act, 0), else: act

    socket
    |> assign(busy: busy, problem: nil, sent: nil)
    |> start_async({:act, act}, fn -> {run(chat, act), asks(chat)} end)
  end

  defp run(chat, {:ask, question, domain}), do: ask(chat, question, domain)
  defp run(chat, {:send, text}), do: tell(chat, String.trim(text))
  defp run(%{there: nil, card: card}, :stop), do: Asks.stop(card)

  defp run(%{there: row}, :stop),
    do: with({:error, why} <- Remote.stop_card_ask(row), do: {:error, words(why, row)})

  defp done(socket, _act, {:error, words}), do: assign(socket, problem: words, sent: nil)
  defp done(socket, _act, {:pick, domains}), do: assign(socket, pick: domains, problem: nil)
  defp done(socket, :stop, _stopped), do: assign(socket, problem: nil)
  defp done(socket, {:use, _changes, _seen}, :ok), do: assign(socket, problem: nil)

  defp done(socket, {:ask, question, _domain}, :ok),
    do: socket |> assign(open?: true, pick: nil, problem: nil, sent: nil) |> went(question)

  defp done(socket, {:send, text}, :ok),
    do: socket |> assign(problem: nil, sent: sent(socket.assigns.chat)) |> went(text)

  defp take(%{remote: remote, draft: draft}, {:use, changes, seen}, actor) do
    there = remote && {remote.data.instance, remote.data.remote_id}

    case DraftText.change(there, draft.ref, actor, seen, changes) do
      {:ok, _hold} -> if remote, do: :ok, else: Attention.broadcast()
      {:error, :changed} -> {:error, DraftText.changed()}
      {:error, reason} -> {:error, DraftText.why(reason, there)}
    end
  end

  defp asks(%{there: nil, card: card}), do: Asks.list(card)
  defp asks(%{there: row}), do: remote_asks(row)

  # The browser lets go of the words once it reads here that they went, and not before.
  defp went(%{assigns: %{went: {n, _before}}} = socket, words),
    do: assign(socket, went: {n + 1, words})

  ## The questions

  defp ask(%{there: nil, remote: remote, card: card}, question, domain) do
    domain = Enum.find([:work, :personal], &(to_string(&1) == domain))

    with %Row{} = row <- remote || Asks.waiting(card),
         {:ok, _ask} <- Asks.ask(row, question, domain: domain) do
      :ok
    else
      nil -> {:error, "This card no longer waits."}
      other -> other
    end
  end

  defp ask(%{there: row}, question, domain) do
    case Remote.ask_card(row, question, domain) do
      {:ok, _ask} -> :ok
      {:pick, domains} -> {:pick, domains}
      {:error, reason} -> {:error, words(reason, row)}
    end
  end

  defp words({:refused, text}, row) when is_binary(text), do: named(text, row)
  defp words(:gone, _row), do: "This card no longer waits."
  defp words(:timeout, row), do: "#{row.data.instance} did not answer in time."
  defp words(_away, row), do: "#{row.data.instance} is out of reach. Ask again once it is back."

  # What a linked machine says of itself, for a reader who sits at another one.
  defp named("This machine " <> rest, %Row{data: %{instance: name}}), do: "#{name} #{rest}"
  defp named(words, _row), do: words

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

  # A draft's questions are open on every page that draws it, so those listen only while an
  # answer is on its way.
  defp follow(%{assigns: %{chat: %{there: nil} = chat, asks: asks, myself: myself}} = socket) do
    view = self()
    card = chat.card

    if connected?(socket) and (chat.draft == nil or thinking?(asks)),
      do:
        socket
        |> cancel_async(:follow)
        |> start_async(:follow, fn -> listen(view, myself, card) end),
      else: socket
  end

  # A linked machine is asked once on opening, and then only while an answer is on its way.
  defp follow(%{assigns: %{chat: %{there: row}, asks: asks, loaded?: loaded?}} = socket) do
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
      model: text(ask["model"]),
      changes: texts(ask["changes"]),
      revision: if(is_integer(ask["revision"]), do: ask["revision"])
    }
  end

  defp text(text) when is_binary(text), do: text
  defp text(_none), do: nil

  defp texts(%{} = changes) do
    case Map.filter(changes, fn {_field, text} -> is_binary(text) end) do
      texts when texts == %{} -> nil
      texts -> texts
    end
  end

  defp texts(_none), do: nil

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

  # Where a question goes when no login may answer it. A turn that waits for the card hears it late.
  defp goes(%{kind: kind}) when kind in [:ask, :question],
    do: "Your question goes to the agent, which reads it after you decide."

  defp goes(_chat), do: "Your question goes to the agent, which answers in its thread."

  @doc "The name of the agent behind a card, inside a sentence."
  @spec agent(String.t() | nil) :: String.t()
  # A worker's name starts with The, which stands inside a sentence here.
  def agent(name)
  def agent("The " <> rest), do: "the " <> rest
  def agent(name), do: name || "the agent"

  ## The words

  @impl Phoenix.LiveComponent
  def render(assigns) do
    assigns =
      assign(assigns,
        thinking?: thinking?(assigns.asks),
        answers: Enum.count(assigns.asks, &(&1.status == :done)),
        last: List.last(assigns.asks),
        one?: assigns.chat.draft != nil,
        writes?: assigns.off == nil or assigns.chat.talks?,
        title: title(assigns),
        shown?: assigns.open? and (assigns.chat.draft == nil or said?(assigns))
      )

    ~H"""
    <section
      id={@id}
      data-card-chat
      data-open={to_string(@shown?)}
      data-busy={@busy}
      data-thinking={@thinking?}
      aria-label="Questions about this card"
      hidden={!@writes? and @asks == []}
      class={[
        "o-card-chat min-w-0 border-line-strong data-[open=true]:border-y data-[open=true]:bg-canvas",
        @class
      ]}
    >
      <.button
        :if={!@open? and (!@one? or @asks != [])}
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
        <span>{@title}</span>
        <span :if={state(@asks, @answers)} id={@id <> "-state"} class="font-normal text-graphite">
          {state(@asks, @answers)}
        </span>
      </.button>
      <div
        :if={@open? or @one?}
        id={@id <> "-talk"}
        phx-hook=".CardChat"
        phx-target={@myself}
        data-draft={"ontic:draft:ask:" <> @chat.card}
        data-one={@one?}
        data-busy={@busy}
        data-went-n={elem(@went, 0)}
        data-went={elem(@went, 1)}
        data-note={@chat.note}
        data-failed={@last && @last.status in [:failed, :stopped] && @last.id}
        data-state={@last && "#{@last.n} #{@last.status}"}
        data-again={@last && @last.status in [:failed, :stopped] && @last.question}
        class={["min-w-0 grid-cols-1 gap-3 px-4 py-3", if(@shown?, do: "grid", else: "hidden")]}
      >
        <div class="flex items-center justify-between gap-2">
          <h3 class="text-body-sm font-semibold text-ink">
            {@title}
          </h3>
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
            <.answer
              id={"#{@id}-ask-#{ask.n}"}
              ask={ask}
              from={@chat.from}
              note={if !@one?, do: @chat.note}
              draft={@chat.draft}
              busy={@busy}
              target={@myself}
            />
          </li>
        </ol>
        <p :if={@off} id={@id <> "-off"} class="text-meta text-ink-2">
          {@off} {if @writes?, do: goes(@chat)}
        </p>
        <div :if={@writes?} data-write class="grid min-w-0 scroll-my-3 gap-2 max-desk:scroll-mb-20!">
          <div :if={!@one?} id={@id <> "-write"} phx-update="ignore" class="grid min-w-0 gap-2">
            <.input
              bare
              type="textarea"
              rows="1"
              class="max-h-32"
              id={@id <> "-field"}
              name="question"
              value=""
              placeholder={@title}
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
          <p :if={@one? and @busy in [:ask, :send]} role="status" class="text-meta text-graphite">
            {if @busy == :ask, do: "Asking…", else: "Sending…"}
          </p>
          <div :if={!@one? or @thinking?} class="flex flex-wrap items-center justify-end gap-2">
            <p
              :if={clock(@chat)}
              id={@id <> "-clock"}
              class="min-w-0 grow basis-60 text-meta text-graphite"
            >
              {clock(@chat)}
            </p>
            <.button
              :if={@chat.talks? and !@one?}
              id={@id <> "-send"}
              type="button"
              size="sm"
              intent={if @off, do: :secondary, else: :tertiary}
              data-send
              disabled={@busy != nil}
              class="max-w-full"
            >
              <.spinner :if={@busy == :send} />
              <span class="truncate">
                {cond do
                  @busy == :send -> "Sending"
                  @off -> "Ask the agent"
                  true -> "Send to #{agent(@chat.name)}"
                end}
              </span>
            </.button>
            <.button
              :if={!@thinking? and !@one? and !@off}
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
              // A draft's one field and its buttons stand in the band beside this component.
              this.one = "one" in this.el.dataset
              // A page that draws the card again moves this component into another box, so it listens
              // on the document and looks for the box each time.
              const on = (type, run, capture = false) =>
                (this.one ? document : this.el).addEventListener(type, e => {
                  if (this.box().contains(e.target)) run(e)
                }, {capture, signal: this.off.signal})
              const field = this.field()
              if (field && !this.one) field.value = readDraft(this.el.dataset.draft)?.text || ""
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
                  if (this.box().querySelector("[data-ask='']")) { if (!this.thinking()) this.push("ask") }
                  else if (this.box().querySelector("[data-send]")) this.push("send")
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
              // While their words are on the way as a question, no button takes them as a note too.
              if (this.one) return on("click", e => {
                if (!(this.busy || this.el.dataset.busy) || !e.target.closest("[data-card-foot] button")) return
                e.preventDefault()
                e.stopImmediatePropagation()
              }, true)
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
                this.fill(again)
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
              this.fill("")
            },
            // A new line pushes the field out of a card that scrolls. The newest words come first.
            inReach() {
              this.state = this.el.dataset.state
              const write = this.el.querySelector("[data-write]")
              if (!write) return
              // In the workbench the card's buttons stick over its end, as tall as their labels make them.
              const foot = this.el.closest(".o-workbench-item")?.querySelector("[data-card-foot], [id$='-controls']")
              if (foot) write.style.setProperty("scroll-margin-bottom", foot.offsetHeight + 8 + "px", "important")
              write.scrollIntoView({block: "nearest"})
              // Beside the card the questions scroll by themselves, and the field sticks in sight.
              this.el.parentElement.scrollTo(0, this.el.parentElement.scrollHeight)
            },
            box() { return this.one ? this.el.parentElement.parentElement : this.el },
            field() { return this.box().querySelector(this.one ? "[data-card-foot] .o-own-words textarea" : "textarea[name=question]") },
            thinking() { return "thinking" in this.el.parentElement.dataset },
            // The field of a draft keeps its words itself.
            fill(words) {
              this.field().value = words
              if (this.one) this.field().dispatchEvent(new Event("input", {bubbles: true}))
              else this.keep()
            },
            problem(words) {
              const line = this.box().querySelector(this.one ? "[data-card-foot] [data-problem]" : "[data-problem]")
              if (line) line.textContent = words || ""
            },
            keep() {
              if (this.one) return
              const text = this.field().value
              if (text.trim()) typeDraft(this.el.dataset.draft, {text})
              else dropDraft(this.el.dataset.draft)
            },
            push(event, more = {}) {
              const question = this.field().value
              if (this.one && event === "ask" && this.box().querySelector("[data-card-foot] [data-files-list] li"))
                return this.problem("A question takes words alone. Remove the file to ask.")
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
  attr :draft, :map, required: true
  attr :busy, :atom, required: true
  attr :target, :any, required: true
  attr :from, :string, default: nil, doc: "the linked machine that wrote the answer"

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
    <.agent_words
      :if={@ask.reply not in [nil, ""]}
      id={@id <> "-reply"}
      text={@ask.reply}
      from={@from}
    />
    <.suggested
      :if={@draft && @ask.changes && !@ask.revision}
      id={@id}
      ask={@ask}
      draft={@draft}
      busy={@busy}
      target={@target}
    />
    <div class="flex flex-wrap items-center gap-x-2 gap-y-1 text-meta text-graphite">
      <span>{by(@ask)}{@ask.revision && " · made version #{@ask.revision + 1}"}</span>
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

  # A new text that was not saved, since the draft had changed after the question.
  defp suggested(assigns) do
    ~H"""
    <div id={@id <> "-suggested"} class="grid min-w-0 gap-2">
      <p class="text-meta text-ink">
        {@ask.error || "The draft changed after you asked, so this text is not in it."}
      </p>
      <div :for={{field, text} <- @ask.changes} class="grid min-w-0 gap-1">
        <p :if={map_size(@draft.texts) > 1} class="text-caption font-semibold text-graphite">
          {DraftText.label(field)}
        </p>
        <p
          class="rounded-md bg-well px-3 py-2.5 text-body-sm whitespace-pre-wrap text-ink wrap-anywhere"
          phx-no-format
        >{text}</p>
      </div>
      <.button
        :if={@draft.changes? and Map.take(@draft.texts, Map.keys(@ask.changes)) != @ask.changes}
        id={@id <> "-use"}
        type="button"
        size="sm"
        class="justify-self-start"
        phx-click="use"
        phx-target={@target}
        phx-value-n={@ask.n}
        phx-value-revision={@draft.revision}
        disabled={@busy != nil}
      >
        {if @busy == :use, do: "Saving…", else: "Use this text"}
      </.button>
    </div>
    """
  end

  defp title(%{chat: %{draft: %{}}}), do: "Questions"
  defp title(%{off: nil}), do: "Ask about this"
  defp title(%{chat: %{talks?: true}}), do: "Ask the agent"
  defp title(_nobody), do: "Questions"

  defp said?(%{asks: asks, pick: pick, problem: problem, sent: sent, busy: busy}),
    do: asks != [] or Enum.any?([pick, problem, sent, busy])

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
