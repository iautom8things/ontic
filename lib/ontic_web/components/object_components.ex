defmodule OnticWeb.ObjectComponents do
  @moduledoc """
  The objects a thread raises for the owner (06): the Ask me approval object
  for an ask hold, the hold object for a held tool call, the sign-off object
  for a draft hold, the turn-end object of a turn that crashed, hung, hit a
  quota, lost its login or met a restart, and the line a deep link to a
  missing item reads.

  Home's objects (ontic.attention) live here too, one per kind of row in
  the Waiting on you index: mcpd cards, reports and the backfill digest,
  conflicts, proposals, agent changes, notes, bw tickets,
  quota-ended turns, and command routines that fail or have
  something to say. Their buttons follow the button
  table: filled orange only for Approve, "Approve and confirm N facts" and
  Thumbs up; Deny, Retry and every other control are bordered. On a delete
  Deny is filled and the approval bordered. Their events
  start with `att_` and `OnticWeb.ThreadLive.Home` handles them.

  Decision controls draw only on the seed-only --o-safe-* tokens, so no look
  can hide them (ontic.web.threads.req.approval_object), and a settled
  object shows its receipt with no control. No control offers always, and
  no decision here raises a toast with Undo.
  """
  use OnticWeb, :html

  import OnticWeb.Components.CardChat, only: [ask_buttons: 1, card_chat: 1]
  import OnticWeb.Components.HoldWords, only: [agent_words: 1, exact_words: 1, line_words: 1]
  import OnticWeb.Components.OwnWords, only: [own_words: 1]
  import OnticWeb.ShellComponents, only: [badge: 1, lamp: 1]

  alias Ontic.{Attachments, Attention, Holds, Stamp}
  alias Ontic.Agents.Presence
  alias Ontic.CommandRoutines.{Routine, Run}
  alias Ontic.Fleet.{KeptAnswers, Remote}
  alias Ontic.Attention.{Commands, LeftWaiting, Row}
  alias Ontic.Holds.{About, Draft, Hold, Words}
  alias Ontic.Mcpd.Cards
  alias Ontic.Ontology.Fact
  alias OnticWeb.Components.{CommandComponents, DraftSend, DraftText, ThreadTrustComponents}
  alias OnticWeb.ThreadLive.Home

  alias OnticWeb.{
    FactComponents,
    Glyphs,
    HandoverComponents,
    PageLinks,
    ProjectComponents,
    ThreadComponents
  }

  alias OnticWeb.{SnoozeMenu, UpdateComponents}

  # An impact longer than three lines on the phone folds where the choices are pinned.
  @impact_chars 180

  @doc "An object entry by its type: :ask, :hold or :ended."
  attr :entry, :map, required: true
  attr :thread, :map, default: nil
  attr :events_to, :any, default: nil, doc: "the component its taps go to, the page by default"

  attr :chat, :map, default: nil, doc: "what card_chat/1 asks about"

  def object(%{entry: %{type: :ask}} = assigns) do
    ~H"""
    <.ask_object
      chat={@chat}
      hold={@entry.hold}
      who={@entry[:who] || who_name(@thread)}
      pick={@entry[:pick] || pick(@thread)}
      prefix={@entry[:prefix] || ""}
      instance={here(@entry.hold)}
      events_to={@events_to}
    />
    """
  end

  def object(%{entry: %{type: :question}} = assigns) do
    ~H"""
    <.question_object
      chat={@chat}
      hold={@entry.hold}
      who={@entry[:who] || who_name(@thread)}
      pick={@entry[:pick] || pick(@thread)}
      prefix={@entry[:prefix] || ""}
      events_to={@events_to}
    />
    """
  end

  def object(%{entry: %{type: :hold, hold: %Hold{kind: :draft} = hold}} = assigns) do
    who = assigns.entry[:who] || who_name(assigns.thread)

    assigns =
      assign(assigns,
        view: assigns.entry[:signoff],
        who: who,
        pick: assigns.entry[:pick] || pick(assigns.thread),
        id: (assigns.entry[:prefix] || "") <> "signoff-" <> hold.ref
      )

    ~H"""
    <.signoff_object
      :if={@view}
      chat={@chat}
      id={@id}
      view={@view}
      who={@who}
      pick={@pick}
      preparing={@entry[:signoff_loading] == true}
      instance={here(@entry.hold)}
      preparation_failure={@entry[:preparation_failure]}
      events_to={@events_to}
    />
    """
  end

  def object(%{entry: %{type: :hold, hold: %Hold{kind: :cross_domain}}} = assigns) do
    ~H"""
    <.cross_domain_object
      chat={@chat}
      hold={@entry.hold}
      pick={@entry[:pick] || pick(@thread)}
      prefix={@entry[:prefix] || ""}
      instance={here(@entry.hold)}
      events_to={@events_to}
    />
    """
  end

  def object(%{entry: %{type: :hold, hold: %Hold{kind: :decision_ask}}} = assigns) do
    ~H"""
    <.decision_ask_object
      chat={@chat}
      pinned={@entry[:pinned] || false}
      hold={@entry.hold}
      who={@entry[:who] || who_name(@thread)}
      pick={@entry[:pick] || pick(@thread)}
      prefix={@entry[:prefix] || ""}
      events_to={@events_to}
    />
    """
  end

  def object(%{entry: %{type: :hold, hold: %Hold{kind: :routine_proposal}}} = assigns) do
    ~H"""
    <.routine_proposal_object
      chat={@chat}
      hold={@entry.hold}
      who={@entry[:who] || who_name(@thread)}
      pick={@entry[:pick] || pick(@thread)}
      prefix={@entry[:prefix] || ""}
      events_to={@events_to}
    />
    """
  end

  def object(%{entry: %{type: :hold}} = assigns) do
    ~H"""
    <.hold_object
      chat={@chat}
      hold={@entry.hold}
      who={@entry[:who] || who_name(@thread)}
      pick={@entry[:pick] || pick(@thread)}
      prefix={@entry[:prefix] || ""}
      instance={here(@entry.hold)}
      events_to={@events_to}
    />
    """
  end

  def object(%{entry: %{type: :ended}} = assigns) do
    ~H"""
    <.ended_object ended={@entry} />
    """
  end

  @doc false
  def prepare_signoffs([], _thread), do: []

  def prepare_signoffs(entries, thread) do
    facts =
      entries
      |> Enum.flat_map(& &1.hold.cites)
      |> Enum.uniq()
      |> Attention.facts()
      |> Map.new(&{&1.id, &1})

    cards =
      for %{"client" => "ontic", "hold" => ref} = card <- Ontic.Mcpd.Poller.cards(),
          into: %{},
          do: {ref, card}

    Enum.map(entries, fn entry ->
      hold = entry.hold
      who = entry[:who] || who_name(thread)
      card = if Map.has_key?(entry, :card), do: entry.card, else: cards[hold.ref]
      cited = for id <- hold.cites, fact = facts[id], do: fact

      entry
      |> Map.put(:signoff, signoff_view(hold, card, who, cited))
      |> Map.delete(:signoff_loading)
    end)
  end

  @doc false
  def pending_signoff(entry, thread) do
    previous = entry[:signoff] || %{}
    hold = entry.hold
    who = entry[:who] || who_name(thread)
    cited = Enum.filter(previous[:facts] || [], &(&1.id in hold.cites))
    Map.put(entry, :signoff, signoff_view(hold, previous[:card], who, cited))
  end

  defp signoff_view(hold, card, who, cited) do
    view = Attention.signoff(%{hold | cites: []}, card, who)
    n = Enum.count(cited, &Attention.unreviewed?/1)

    confirms = Attention.confirms(hold, n)

    consequence =
      case confirms do
        0 when n > 0 -> " The text changed, so the facts it cites stay unreviewed."
        0 -> ""
        1 -> " You also confirm the 1 unreviewed fact it cites."
        n -> " You also confirm the #{n} unreviewed facts it cites."
      end

    %{
      view
      | hold: hold,
        facts: cited,
        unreviewed: n,
        approve: Attention.approve_label(confirms),
        if_approve: view.if_approve <> consequence
    }
  end

  # A worker's thread name is its ticket's title, an imperative, so its
  # cards' sentences name it by its ref (Ontic.Workers.subject/1).
  @doc "The name a card's sentences give a thread's agent."
  @spec who_name(map() | nil) :: String.t()
  def who_name(%{kind: :worker, ref: ref}) when is_binary(ref), do: Ontic.Workers.subject(ref)
  def who_name(%{name: name}), do: name
  def who_name(_thread), do: "The agent"

  # This machine's name, on what waits for the owner here.
  defp here(%Hold{status: :pending}), do: Ontic.Instances.name()
  defp here(_settled), do: nil

  defp pick(%{mark: mark}), do: mark
  defp pick(_thread), do: nil

  ## Ask me

  @doc """
  The Ask me approval object for an ask hold: the agent's icon, the tray
  "Ask me: <words>" (`Ontic.Holds.ask_words/1`), the lamp "Your call", what the agent wants to do and
  where, what each answer does and the controls the hold offers: Deny,
  Allow once and, when the gate allows the call, Allow for this session.
  A settled ask shows its receipt and no control.
  """
  attr :hold, Hold, required: true
  attr :who, :string, required: true
  attr :pick, :map, default: nil
  attr :fold, :string, default: nil, doc: "on Home, the index row its title folds it back into"

  attr :snooze, :any,
    default: true,
    doc: "what names a peer's hold to the snooze menu, nil for none"

  attr :prefix, :string,
    default: "",
    doc: "a prefix for its DOM ids, such as pinned- under the header"

  attr :down, :boolean, default: false, doc: "its source is out of reach, so its buttons are off"

  attr :remote, :string,
    default: nil,
    doc: "the Waiting on you row id of a peer's hold, whose decisions go to that peer"

  attr :instance, :string, default: nil, doc: "the machine it waits on, tagged in its tray"
  attr :raises?, :boolean, default: true, doc: "its machine takes a raised limit from here"
  attr :thread, :map, default: nil, doc: "the thread it came from, by name and path"
  attr :project, :string, default: nil, doc: "the project it belongs to, attributed in its tray"
  attr :note, :string, default: nil, doc: "why its buttons are off, on a peer's hold"
  attr :events_to, :any, default: nil, doc: "the component its taps go to, the page by default"

  attr :chat, :map, default: nil, doc: "what card_chat/1 asks about"

  def ask_object(assigns) do
    %{hold: hold} = assigns
    offers = hold.payload["offers"] || []
    limit = hold.payload["soft_limit"]
    command = hold.payload["command"]
    input = hold.payload["input"] || if(command, do: %{"command" => command}, else: nil)

    assigns =
      assign(assigns,
        pending?: hold.status == :pending,
        asks?: Hold.asking?(hold),
        session?: "allow_session" in offers,
        limit: limit,
        permanent?: "raise_limit" in offers and assigns.raises?,
        id: assigns.prefix <> "ask-" <> hold.ref,
        cwd: hold.payload["cwd"],
        command: command,
        input: input,
        words: Holds.ask_words(hold),
        title: Ontic.Activity.ask_title(hold.tool, input),
        described?: described?(hold.tool, input)
      )

    ~H"""
    <section
      id={@id}
      data-status={hold_status(@hold)}
      data-folded={Hold.snoozed?(@hold) and folds?(@id)}
      data-pill={"Allow " <> @words}
      class={[
        "max-w-(--o-layout-object) overflow-hidden rounded-obj border bg-raised data-folded:*:border-b-0 data-folded:*:not-first:hidden",
        if(@asks?, do: "border-line-strong shadow-raise", else: "border-line")
      ]}
    >
      <.tray
        id={@id <> "-tray"}
        pick={@pick}
        fold={@fold}
        toggle={@id <> "-toggle"}
        card={@id}
        hold={@hold}
        snooze={@snooze}
      >
        Allow {@words}
        <:lamp>
          <.project_tag :if={@project} id={@id <> "-project"} name={@project} />
          <.peer_place :if={@instance} id={@id} instance={@instance} thread={@thread} />
          <.lamp :if={@asks?} kind="turn" id={@id <> "-lamp"}>Your call</.lamp>
          <.lamp :if={!@asks?} kind={settled_lamp(@hold)}>{settled_word(@hold)}</.lamp>
        </:lamp>
      </.tray>
      <div :if={@pending?} class="grid grid-cols-1 gap-3 px-4 py-3.5">
        <p
          :if={@described?}
          id={@id <> "-title"}
          class="text-body font-semibold text-ink wrap-anywhere"
        >
          {@who} {@title}
        </p>
        <p id={@id <> "-asked"} class="flex items-start gap-1.5 text-meta text-graphite">
          <.icon name={Ontic.Icons.of(:time)} class="mt-0.5 size-3.5 shrink-0" />
          {if(@described?, do: "Asked", else: @who <> " asked")} {Stamp.at(@hold.inserted_at)}.
        </p>
        <div :if={@command} class="grid gap-1 rounded-md bg-well px-3 py-2.5">
          <span id={@id <> "-tool"} class="text-caption font-semibold text-graphite">Command</span>
          <code
            id={@id <> "-input"}
            class="min-w-0 font-mono text-code whitespace-pre-wrap text-ink wrap-anywhere"
            phx-no-format
          >{@command}</code>
        </div>
        <p :if={@limit} id={@id <> "-input"} class="text-body text-ink wrap-anywhere">
          {@hold.target}
        </p>
        <div :if={!@command && !@limit} class="grid gap-2">
          <ThreadComponents.rows
            :if={is_map(@input)}
            id={@id <> "-rows"}
            rows={Ontic.Activity.rows(@input, full: true)}
            full
          />
          <code
            :if={!is_map(@input)}
            id={@id <> "-input"}
            class="min-w-0 rounded-md bg-well px-3 py-2.5 font-mono text-code whitespace-pre-wrap text-ink wrap-anywhere"
            phx-no-format
          >{@hold.target}</code>
          <details :if={is_map(@input)} id={@id <> "-exact"} class="group/exact text-meta">
            <summary class="flex min-h-(--o-hit) cursor-pointer list-none items-center gap-1.5 font-semibold text-ink-2 desk:min-h-(--o-control-sm)">
              <.icon
                name="hero-chevron-right-micro"
                class="size-3.5 transition-transform group-open/exact:rotate-90"
              /> Exact input
            </summary>
            <div class="grid gap-1.5 pt-1">
              <pre
                id={@id <> "-exact-json"}
                class="max-h-72 overflow-y-auto rounded-md bg-well px-3 py-2.5 font-mono text-code whitespace-pre-wrap text-ink wrap-anywhere"
                phx-no-format
              >{exact(@input)}</pre>
              <.button
                type="button"
                intent={:tertiary}
                size="xs"
                data-copy-from={@id <> "-exact-json"}
                class="justify-self-start"
              >
                <span data-copy-label>Copy</span>
              </.button>
            </div>
          </details>
        </div>
        <.hidden_part id={@id} hold={@hold} />
        <p :if={@cwd} class="text-meta text-graphite wrap-anywhere">In {@cwd}.</p>
        <p :if={@permanent?} class="text-meta text-graphite">
          Raising the limit changes it for every session.
        </p>
        <dl
          :if={!@limit}
          class="grid grid-cols-1 overflow-hidden rounded-md border border-line text-meta"
        >
          <div class="flex flex-col gap-0.5 bg-well px-3 py-2 desk:flex-row desk:gap-3">
            <dt class="flex shrink-0 items-center gap-1.5 font-semibold text-ink desk:w-28">
              <.icon name="hero-check-micro" class="size-3.5" /> If you allow
            </dt>
            <dd class="min-w-0 text-ink-2 wrap-anywhere">
              It runs once. The next tool call asks again.
            </dd>
          </div>
          <div class="flex flex-col gap-0.5 border-t border-line px-3 py-2 desk:flex-row desk:gap-3">
            <dt class="flex shrink-0 items-center gap-1.5 font-semibold text-ink desk:w-28">
              <.icon name="hero-x-mark-micro" class="size-3.5" /> If you deny
            </dt>
            <dd class="min-w-0 text-ink-2 wrap-anywhere">
              Nothing runs. {@who} reads that you said no.
            </dd>
          </div>
        </dl>
        <.card_chat id={@id} chat={@chat} class="-mx-4" />
        <div data-card-foot data-own-words class="grid min-w-0 gap-3">
          <.remote_note id={@id <> "-note"} note={@note} />
          <.own_words id={@id} hold={@hold} remote={@remote} thread={@thread} note_only? />
          <div
            id={@id <> "-controls"}
            data-scope="safe"
            class={controls_class(if(@session? && !@limit, do: 2, else: 1))}
          >
            <.button
              id={@id <> "-deny"}
              type="button"
              intent={deny_intent(@hold)}
              safe
              phx-target={@events_to}
              {click(@remote, "deny", %{"phx-click" => "deny", "phx-value-hold" => @hold.id})}
              disabled={@down}
              class="min-w-0 max-desk:px-2 max-desk:whitespace-normal"
            >
              Deny
            </.button>
            <.button
              :if={@session?}
              id={@id <> "-allow-session"}
              type="button"
              safe
              phx-target={@events_to}
              {click(@remote, "allow_session", %{"phx-click" => "allow_session", "phx-value-hold" => @hold.id})}
              disabled={@down}
              class="min-w-0 max-desk:px-2 max-desk:whitespace-normal"
            >
              Allow for this session
            </.button>
            <.button
              :if={@limit && @permanent?}
              id={@id <> "-raise-limit"}
              type="button"
              safe
              phx-target={@events_to}
              {click(@remote, "raise_limit", %{"phx-click" => "raise_limit", "phx-value-hold" => @hold.id})}
              disabled={@down}
              class="min-w-0 max-desk:whitespace-normal"
            >
              Raise to {@limit["needed"]} permanently
            </.button>
            <.button
              id={@id <> "-allow-once"}
              type="button"
              intent={approve_intent(@hold)}
              safe
              phx-target={@events_to}
              {click(@remote, "allow_once", %{"phx-click" => "allow_once", "phx-value-hold" => @hold.id})}
              disabled={@down}
              class="col-span-full min-w-0 max-desk:whitespace-normal"
            >
              Allow once
            </.button>
          </div>
        </div>
      </div>
      <.receipt :if={!@pending?} id={@id <> "-receipt"} hold={@hold} />
    </section>
    """
  end

  ## An agent's question

  @doc """
  Where Answer on Home's row and Open thread on its card for a question go: its
  thread, with the question pinned under the header. nil when Ontic cannot tell
  its thread.
  """
  @spec question_link(Row.t()) :: String.t() | nil
  def question_link(%Row{data: %{path: path, hold: %Hold{ref: ref}}}) when is_binary(path),
    do: path <> "?" <> URI.encode_query(%{"item" => ref})

  def question_link(_row), do: nil

  @doc """
  The card for a question an agent put to the owner
  (ontic.web.threads.req.question_card): Claude's AskUserQuestion or
  Codex's requestUserInput, one or more questions in one card. Each
  question is a fieldset: its short header, the question, its options as one
  joined `choice_list/1` (pick any for a pick-any question) whose last row is
  a field for something else when the agent takes one, and a password field for a
  secret answer, which Ontic never keeps. Submit answers stays off until
  every question has an answer; Dismiss refuses them all. Settled, the
  card reads what they answered, or that they dismissed it, or that the turn
  ended first. On Home it also has Open thread.
  """
  attr :hold, Hold, required: true
  attr :who, :string, required: true
  attr :pick, :map, default: nil
  attr :fold, :string, default: nil, doc: "on Home, the index row its title folds it back into"

  attr :snooze, :any,
    default: true,
    doc: "what names a peer's hold to the snooze menu, nil for none"

  attr :prefix, :string, default: ""
  attr :link, :string, default: nil, doc: "the thread it came from, on Home"
  attr :down, :boolean, default: false, doc: "its machine is out of reach, so its buttons are off"
  attr :away, :boolean, default: false, doc: "its machine is away, and an answer waits for it"
  attr :remote, :string, default: nil, doc: "the row id of a peer's hold, whose answer goes there"
  attr :instance, :string, default: nil, doc: "the machine it waits on, tagged in its tray"
  attr :thread, :map, default: nil, doc: "the thread it came from, by name and path"
  attr :project, :string, default: nil, doc: "the project it belongs to, attributed in its tray"
  attr :note, :string, default: nil, doc: "why its buttons are off, on a peer's hold"
  attr :events_to, :any, default: nil, doc: "the component its taps go to, the page by default"

  attr :chat, :map, default: nil, doc: "what card_chat/1 asks about"

  def question_object(assigns) do
    %{hold: hold} = assigns
    questions = Holds.questions(hold)
    id = assigns.prefix <> "question-" <> hold.ref

    assigns =
      assign(assigns,
        id: id,
        pending?: hold.status == :pending,
        asks?: Hold.asking?(hold),
        questions: Enum.with_index(questions),
        words: question_words(hold.status, questions),
        answers: hold.payload["answers"] || %{},
        # In the thread itself the card has no name of it.
        open: assigns.link || (assigns.remote && assigns.thread[:name] && assigns.thread.path),
        form: to_form(%{"hold" => hold.id}, as: :question, id: id <> "-form")
      )

    ~H"""
    <section
      id={@id}
      data-status={hold_status(@hold)}
      data-folded={Hold.snoozed?(@hold) and folds?(@id)}
      data-pill={if(!@link, do: @words)}
      class={[
        "max-w-(--o-layout-object) overflow-hidden rounded-obj border bg-raised data-folded:*:border-b-0 data-folded:*:not-first:hidden",
        if(@asks?, do: "border-line-strong shadow-raise", else: "border-line")
      ]}
    >
      <.tray
        id={@id <> "-tray"}
        pick={@pick}
        fold={@fold}
        toggle={@id <> "-toggle"}
        card={@id}
        hold={@hold}
        snooze={@snooze}
      >
        {@words}
        <:lamp>
          <.project_tag :if={@project} id={@id <> "-project"} name={@project} />
          <.peer_place :if={@instance} id={@id} instance={@instance} thread={@thread} />
          <.lamp :if={@asks?} kind="turn" id={@id <> "-lamp"}>Your call</.lamp>
          <.lamp :if={!@asks?} kind={question_lamp(@hold)}>{question_word(@hold)}</.lamp>
        </:lamp>
      </.tray>
      <%= cond do %>
        <% @pending? and Hold.answered?(@hold) -> %>
          <div class="grid grid-cols-1 gap-3 px-4 py-3.5">
            <.question_asked id={@id} who={@who} hold={@hold} />
            <.agent_words
              :for={{q, i} <- @questions}
              id={"#{@id}-q-#{i}-text"}
              text={About.words(q["question"], @hold) || ""}
              from={@hold.instance}
              class="text-body font-semibold text-ink"
            />
            <.answer_kept id={@id <> "-answered"} answer={@hold.answer} undo={%{row: @remote}} />
          </div>
        <% @pending? -> %>
          <.form
            for={@form}
            id={@id <> "-form"}
            phx-submit={if(@remote, do: "att_answer", else: "answer_question")}
            phx-target={@events_to}
            phx-hook=".QuestionForm"
            data-off={to_string(@down)}
            data-own-words
            class="group/answers grid grid-cols-1 gap-3 px-4 py-3.5"
          >
            <input :if={!@remote} type="hidden" name="hold" value={@hold.id} />
            <input :if={@remote} type="hidden" name="row" value={@remote} />
            <.question_asked id={@id} who={@who} hold={@hold} />
            <ThreadTrustComponents.act_refused id={@id} hold={@hold} />
            <.about_tiles
              id={@id}
              hold={@hold}
              remote={@remote}
              instance={@instance}
              thread={@thread}
              down={@down or @away}
            />
            <%!-- What they typed stays while the page around it changes. --%>
            <div id={@id <> "-fields"} phx-update="ignore" class="grid min-w-0 grid-cols-1 gap-3">
              <fieldset
                :for={{q, i} <- @questions}
                id={"#{@id}-q-#{i}"}
                data-question
                data-multiple={q["multiple"] == true}
                class={["grid min-w-0 gap-2", i > 0 && "border-t border-line pt-3"]}
              >
                <legend :if={q["header"] not in [nil, ""]} class="contents">
                  <span class="text-caption font-semibold text-graphite">{q["header"]}</span>
                </legend>
                <.agent_words
                  id={"#{@id}-q-#{i}-text"}
                  text={About.words(q["question"], @hold) || ""}
                  from={@hold.instance}
                  class="text-body font-semibold text-ink"
                />
                <p :if={q["multiple"] == true} class="text-meta text-graphite">Pick any</p>
                <.choice_list
                  :if={q["options"] not in [nil, []]}
                  id={"#{@id}-q-#{i}-choices"}
                  multiple={q["multiple"] == true}
                >
                  <.radio_card
                    :for={{option, o} <- Enum.with_index(q["options"])}
                    id={"#{@id}-q-#{i}-o-#{o}"}
                    name={
                      if(q["multiple"] == true,
                        do: "answers[#{i}][pick][]",
                        else: "answers[#{i}][pick]"
                      )
                    }
                    value={option["label"]}
                    label={About.words(option["label"], @hold)}
                    description={plain(About.words(option["description"], @hold))}
                    multiple={q["multiple"] == true}
                    in_list
                  />
                  <:other
                    :if={
                      q["other"] == true and q["secret"] != true and match?([_, _ | _], @questions)
                    }
                    id={"#{@id}-q-#{i}-other"}
                    name={"answers[#{i}][other]"}
                    label={"Your own answer to: " <> About.words(q["question"], @hold)}
                  />
                </.choice_list>
                <.input
                  :if={
                    q["options"] in [nil, []] and q["other"] == true and q["secret"] != true and
                      match?([_, _ | _], @questions)
                  }
                  id={"#{@id}-q-#{i}-other"}
                  name={"answers[#{i}][other]"}
                  value=""
                  bare
                  autocomplete="off"
                  data-other
                  aria-label={"Your own answer to: " <> About.words(q["question"], @hold)}
                  placeholder="Your answer"
                />
                <%= if q["secret"] == true do %>
                  <.input
                    id={"#{@id}-q-#{i}-secret"}
                    type="password"
                    name={"answers[#{i}][password]"}
                    value=""
                    size="sm"
                    bare
                    autocomplete="off"
                    data-other
                    aria-label={"Your answer to: " <> About.words(q["question"], @hold)}
                    aria-describedby={"#{@id}-q-#{i}-secret-note"}
                  />
                  <p id={"#{@id}-q-#{i}-secret-note"} class="text-meta text-graphite">
                    Goes to the agent only. Ontic does not keep it.
                  </p>
                <% end %>
              </fieldset>
            </div>
            <.own_words id={@id} hold={@hold} remote={@remote} thread={@thread} />
            <p id={@id <> "-reason"} data-reason class="text-meta text-graphite">
              {if match?([_], @questions),
                do: "Pick an answer or write one.",
                else: "Answer each question to send."}
            </p>
            <.remote_note id={@id <> "-note"} note={@note} />
            <div
              id={@id <> "-controls"}
              class={[
                "items-center gap-2",
                if(@open,
                  do: "grid grid-cols-1 desk:flex desk:flex-wrap",
                  else: "flex desk:flex-wrap desk:justify-between"
                )
              ]}
            >
              <.button
                id={@id <> "-dismiss"}
                type="button"
                intent={:tertiary}
                phx-target={@events_to}
                {click(@remote, "dismiss", %{"phx-click" => "dismiss_question", "phx-value-hold" => @hold.id})}
                disabled={@down or @away}
                class={[
                  "min-w-0 desk:-ml-3.5",
                  if(@open, do: "max-desk:order-last desk:mr-auto", else: "max-desk:flex-1")
                ]}
              >
                Dismiss
              </.button>
              <.button
                id={@id <> "-submit"}
                type="submit"
                intent={:primary}
                disabled
                class="max-desk:flex-1"
              >
                <%!-- No phx-disable-with: it would put one text in place of the two spans. --%>
                <span data-picked>Submit answers</span>
                <span data-words-only hidden>Send as my answer</span>
              </.button>
              <.button :if={@open} id={@id <> "-open"} intent={:tertiary} navigate={@open}>
                Open thread
              </.button>
            </div>
          </.form>
          <.card_chat id={@id} chat={@chat} />
        <% true -> %>
          <.question_receipt
            id={@id <> "-receipt"}
            hold={@hold}
            questions={@questions}
            answers={@answers}
          />
      <% end %>
      <script :type={Phoenix.LiveView.ColocatedHook} name=".QuestionForm">
        // Submit answers turns on once every question has an answer: a
        // pick, or words in its own field. Typing an answer of their own to a
        // one-choice question clears the pick, and a pick clears the words,
        // so what they see picked is what goes.
        export default {
          mounted() {
            this.el.addEventListener("input", e => this.changed(e.target))
            this.el.addEventListener("change", e => this.changed(e.target))
            this.check()
          },
          updated() { this.check() },
          changed(target) {
            const set = target.closest("[data-question]")
            if (set && set.dataset.multiple !== "true") {
              if (target.matches("[data-other]") && target.value.trim() !== "") {
                set.querySelectorAll("input[type=radio]").forEach(r => { r.checked = false })
              } else if (target.matches("input[type=radio]") && target.checked) {
                set.querySelectorAll("[data-other]").forEach(f => { f.value = "" })
              }
            }
            this.check()
          },
          check() {
            const sets = [...this.el.querySelectorAll("[data-question]")]
            const given = set =>
              set.querySelector("input:checked") ||
              [...set.querySelectorAll("[data-other]")].some(f => f.value.trim() !== "")
            // Their own words answer every question that has no answer, but never a secret one.
            const words = !!this.el.querySelector("[data-note]")?.value
            const done = sets.every(set => given(set) || (words && !set.querySelector("[type=password]")))
            const only = words && !sets.some(given)
            this.el.querySelector("[data-picked]").hidden = only
            this.el.querySelector("[data-words-only]").hidden = !only
            const submit = this.el.querySelector("button[type=submit]")
            if (submit) submit.disabled = !done || this.el.dataset.off === "true"
            const reason = this.el.querySelector("[data-reason]")
            if (reason) reason.hidden = done
          }
        }
      </script>
    </section>
    """
  end

  @doc """
  A question card's fields as answers by question id: a one-choice question
  takes their own words over a pick, a pick-any question takes every pick
  and their words, and a secret question its password field. The `note` of the card
  answers each question that has no answer, but never a secret one. With every question
  answered it goes along with the last.
  """
  @spec question_answers(Hold.t(), term(), term()) :: %{String.t() => [String.t()]}
  def question_answers(hold, params, note \\ nil) do
    params = if is_map(params), do: params, else: %{}
    open = for q <- Holds.questions(hold), q["secret"] != true, do: q["id"]
    answers = given_answers(hold, params)

    case {Words.clean(note), Enum.filter(open, &(answers[&1] == [])), List.last(open)} do
      {nil, _unanswered, _last} -> answers
      {_note, [], nil} -> answers
      {note, [], last} -> Map.update!(answers, last, &(&1 ++ ["Note: " <> note]))
      {note, unanswered, _last} -> Map.merge(answers, Map.new(unanswered, &{&1, [note]}))
    end
  end

  defp given_answers(hold, params) do
    hold
    |> Holds.questions()
    |> Enum.with_index()
    |> Map.new(fn {q, i} ->
      given = Map.get(params, to_string(i), %{})
      picks = given |> Map.get("pick") |> List.wrap() |> Enum.filter(&is_binary/1)

      own =
        Enum.find([given["password"], given["other"]], &(is_binary(&1) and String.trim(&1) != ""))

      answer =
        cond do
          q["multiple"] == true -> picks ++ List.wrap(own)
          own != nil -> [own]
          true -> Enum.take(picks, 1)
        end

      {q["id"], answer}
    end)
  end

  attr :id, :string, required: true
  attr :who, :string, required: true
  attr :hold, Hold, required: true

  defp question_asked(assigns) do
    ~H"""
    <p id={@id <> "-asked"} class="flex items-start gap-1.5 text-meta text-graphite">
      <.icon name={Ontic.Icons.of(:time)} class="mt-0.5 size-3.5 shrink-0" />
      {@who} asked {Stamp.at(@hold.inserted_at)}.
    </p>
    """
  end

  attr :id, :string, required: true
  attr :hold, Hold, required: true
  attr :questions, :list, required: true
  attr :answers, :map, required: true

  defp question_receipt(assigns) do
    ~H"""
    <div id={@id} class="grid gap-2 px-4 py-3 text-body-sm text-ink-2">
      <dl
        :if={@hold.status == :approved}
        class="grid grid-cols-1 overflow-hidden rounded-md border border-line text-meta"
      >
        <div
          :for={{q, i} <- @questions}
          id={"#{@id}-row-#{i}"}
          class={[
            "flex flex-col gap-0.5 px-3 py-2",
            match?([_, _ | _], @questions) && "desk:flex-row desk:gap-3",
            i > 0 && "border-t border-line"
          ]}
        >
          <dt class={[
            "shrink-0 font-semibold text-ink wrap-anywhere",
            match?([_, _ | _], @questions) && "desk:w-40"
          ]}>
            {question_key(q, @questions)}
          </dt>
          <dd class="min-w-0 text-ink-2 wrap-anywhere">{answered(q, @answers)}</dd>
        </div>
      </dl>
      <p id={@id <> "-text"} class="flex items-start gap-2">
        <.icon name={receipt_icon(@hold)} class="mt-0.5 size-4 shrink-0 text-icon" />
        <span class="min-w-0 flex-1">{question_receipt_text(@hold)}</span>
      </p>
    </div>
    """
  end

  # One question's header is already the tray, so its row asks the question.
  defp question_key(%{"question" => text}, [_]) when is_binary(text) and text != "", do: text

  defp question_key(%{"header" => header}, _questions) when is_binary(header) and header != "",
    do: header

  defp question_key(q, _questions), do: q["question"]

  defp answered(%{"secret" => true}, _answers), do: "Hidden"

  defp answered(q, answers) do
    case List.wrap(answers[q["id"]]) do
      [] -> "No answer"
      given -> Enum.map_join(given, ", ", &(Words.said(&1) || "An attachment"))
    end
  end

  # Pending, the tray asks; settled, it names what was asked, since the
  # lamp and the receipt already say how it ended.
  defp question_words(:pending, [_, _ | _] = questions),
    do: "Answer #{length(questions)} questions"

  defp question_words(:pending, _questions), do: "Answer a question"
  defp question_words(_settled, [_, _ | _] = questions), do: "#{length(questions)} questions"
  defp question_words(_settled, [%{"header" => header}]) when header not in [nil, ""], do: header
  defp question_words(_settled, _questions), do: "Question"

  defp question_lamp(%Hold{status: :pending} = hold), do: settled_lamp(hold)
  defp question_lamp(%Hold{status: :approved}), do: "done"
  defp question_lamp(_hold), do: "quiet"

  defp question_word(%Hold{status: :pending} = hold), do: waiting_word(hold) || settled_word(hold)
  defp question_word(%Hold{status: :approved}), do: "Answered"
  defp question_word(%Hold{status: :denied}), do: "Dismissed"
  defp question_word(_hold), do: "Withdrawn"

  defp question_receipt_text(%Hold{status: :approved} = hold),
    do: "Answered #{Stamp.at(hold.updated_at)}."

  defp question_receipt_text(%Hold{status: :denied, result: "Dismissed: " <> words} = hold),
    do: "Dismissed #{Stamp.at(hold.updated_at)}: #{words}"

  defp question_receipt_text(%Hold{status: :denied} = hold),
    do: "Dismissed #{Stamp.at(hold.updated_at)}. The agent reads that you passed."

  defp question_receipt_text(%Hold{result: result}) when is_binary(result), do: result
  defp question_receipt_text(_hold), do: Holds.turn_receipt()

  # Whether the call carries a description, so its title says something the
  # tray does not. Without one the title would only restate the tray.
  defp described?(tool, input) when is_map(input),
    do:
      Ontic.Activity.ask_title(tool, input) !=
        Ontic.Activity.ask_title(tool, Map.delete(input, "description"))

  defp described?(_tool, _input), do: false

  # The canonical JSON the gate compares, for the Exact input disclosure.
  defp exact(input) do
    input
    |> Ontic.Runtime.Gate.Normalize.canonical()
    |> Jason.decode()
    |> case do
      {:ok, term} -> Jason.encode!(term, pretty: true)
      _ -> Ontic.Runtime.Gate.Normalize.canonical(input)
    end
  end

  # Phone: the secondary controls share one row in equal columns and the
  # primary (last) sits full width under them. Desk: one row, right-aligned.
  defp controls_class(secondaries),
    do: [
      "grid gap-2 desk:flex desk:flex-wrap desk:justify-end",
      if(secondaries == 2, do: "grid-cols-2", else: "grid-cols-1")
    ]

  @doc "How Deny draws on a held call: filled on a delete, else bordered."
  @spec deny_intent(Hold.t()) :: :primary | :secondary
  def deny_intent(hold), do: if(Holds.delete?(hold), do: :primary, else: :secondary)

  @doc "How the approval beside Deny draws: bordered on a delete, else the filled orange."
  @spec approve_intent(Hold.t()) :: :secondary | :irreversible
  def approve_intent(hold), do: if(Holds.delete?(hold), do: :secondary, else: :irreversible)

  # A decision button's click: its event on this machine's hold, or, on a
  # peer's (`remote`, its row id), att_remote with the decision, which Home
  # sends to that peer.
  defp click(nil, _decision, local), do: local

  defp click(row, decision, _local),
    do: %{"phx-click" => "att_remote", "phx-value-row" => row, "phx-value-decision" => decision}

  # Why a peer's object has its buttons off: its machine is out of reach,
  # or its mcpd is not connected.
  attr :id, :string, required: true
  attr :note, :string, default: nil

  defp remote_note(assigns) do
    ~H"""
    <p :if={@note} id={@id} role="status" class="text-meta text-graphite wrap-anywhere">{@note}</p>
    """
  end

  # A check only for a call that went ahead.
  # What a card says of its hold: the status, or that the owner put it away.
  defp hold_status(hold) do
    cond do
      Hold.answered?(hold) -> "answered"
      Hold.snoozed?(hold) -> "snoozed"
      true -> hold.status
    end
  end

  defp settled_lamp(%Hold{status: :approved}), do: "done"

  defp settled_lamp(hold) do
    cond do
      waiting_word(hold) -> "queued"
      Hold.answered?(hold) -> "done"
      true -> "quiet"
    end
  end

  # An answer that is still on this machine (ontic.attention.kept_answers). The line beside it can
  # be cut before it says so.
  defp waiting_word(%Hold{status: :pending, answer: %{"for" => _, "tried" => true}}),
    do: "No reply yet"

  defp waiting_word(%Hold{status: :pending, answer: %{"for" => _}}), do: "Not sent yet"
  defp waiting_word(_hold), do: nil

  defp settled_word(hold) do
    if Hold.snoozed?(hold),
      do: "Snoozed until " <> Stamp.stamp(hold.snoozed_until, DateTime.utc_now()),
      else: waiting_word(hold) || decided_word(hold)
  end

  defp decided_word(%Hold{kind: kind, status: :approved}) when kind in [:ask, :cross_domain],
    do: "Allowed"

  defp decided_word(%Hold{kind: :decision_ask, status: status})
       when status in [:approved, :pending],
       do: "Decided"

  defp decided_word(%Hold{kind: kind, status: :denied})
       when kind in [:decision_ask, :routine_proposal],
       do: "Dismissed"

  defp decided_word(%Hold{kind: kind, status: :withdrawn} = hold)
       when kind in [:draft, :decision_ask, :routine_proposal],
       do: if(Hold.by_ontic?(hold), do: "Settled by Ontic", else: "Withdrawn")

  defp decided_word(%Hold{kind: :tool, result: "Run free let it run."}), do: "Run free"
  defp decided_word(%Hold{status: :approved}), do: "Approved"
  defp decided_word(%Hold{status: :denied}), do: "Denied"
  defp decided_word(%Hold{status: :withdrawn}), do: "Turn ended"
  defp decided_word(%Hold{status: status}), do: status |> to_string() |> String.capitalize()

  @doc "The receipt of a settled hold: what was decided and when, and nothing to press."
  attr :id, :string, required: true
  attr :hold, Hold, required: true

  def receipt(assigns) do
    assigns =
      assign(assigns,
        target: receipt_target(assigns.hold),
        rows: receipt_rows(assigns.hold),
        text: receipt_text(without_note(assigns.hold)),
        sent: edited_text(assigns.hold),
        said: approved_note(assigns.hold)
      )

    ~H"""
    <p id={@id} class="flex items-start gap-2 px-4 py-3 text-body-sm text-ink-2">
      <.icon name={receipt_icon(@hold)} class="mt-0.5 size-4 shrink-0 text-icon" />
      <span class="min-w-0 flex-1">
        {@text}
        <span
          :if={@sent}
          id={@id <> "-sent"}
          class="mt-1.5 block rounded-md bg-well px-3 py-2 whitespace-pre-wrap text-ink wrap-anywhere"
          phx-no-format
        >{@sent}</span>
        <span
          :if={@target}
          id={@id <> "-target"}
          class="block truncate font-mono text-code text-graphite"
        >
          {@target}
        </span>
        <span
          :if={@said}
          id={@id <> "-said"}
          class="block whitespace-pre-line text-ink wrap-anywhere"
          phx-no-format
        >Your note: {@said}</span>
        <span
          :for={{{key, value, _mono?}, i} <- Enum.with_index(@rows)}
          id={"#{@id}-row-#{i}"}
          class="block truncate text-meta text-graphite"
        >
          <b class="font-semibold">{key}</b> {value}
        </span>
      </span>
    </p>
    """
  end

  # The note stands under the receipt with its own line breaks.
  defp without_note(%Hold{kind: :decision_ask} = hold) do
    case decided(hold) do
      %{"choice" => "" <> _ = choice, "note" => "" <> _} -> %{hold | result: "Decided: #{choice}"}
      _no_note -> hold
    end
  end

  defp without_note(hold), do: hold

  # A No has the note in its words already.
  defp approved_note(%Hold{kind: :decision_ask} = hold),
    do: with("" <> _ = note <- decided(hold)["note"], do: Words.shown(note))

  defp approved_note(%Hold{status: :approved, answer: %{"note" => note}}), do: Words.shown(note)
  defp approved_note(_hold), do: nil

  # What a receipt names under its words: a shell call's command whole, or
  # the target a hold names (a draft's recipient). An ask for any other call
  # reads its input as rows instead, never the canonical JSON its target
  # holds for the gate.
  defp receipt_target(%Hold{payload: %{"command" => command}}) when is_binary(command),
    do: command

  defp receipt_target(%Hold{kind: kind})
       when kind in [:ask, :cross_domain, :decision_ask, :routine_proposal],
       do: nil

  defp receipt_target(%Hold{target: target}) when is_binary(target) do
    if String.starts_with?(String.trim_leading(target), ["{", "["]), do: nil, else: target
  end

  defp receipt_target(_hold), do: nil

  defp receipt_rows(%Hold{payload: %{"command" => command}}) when is_binary(command), do: []

  defp receipt_rows(%Hold{kind: :ask, payload: %{"input" => %{} = input}}),
    do: Ontic.Activity.rows(input)

  defp receipt_rows(_hold), do: []

  defp receipt_icon(%Hold{status: :approved}), do: "hero-check-circle-mini"
  defp receipt_icon(%Hold{status: :denied}), do: "hero-x-circle-mini"
  defp receipt_icon(_hold), do: "hero-minus-circle-mini"

  @doc """
  What a settled hold's receipt reads, with the decision's time where the
  decision is: "Allowed once at 09:12.", "Denied at 09:12: too risky.",
  "Approved at 09:12. It ran at 09:13.", "Sent at 09:12.". Each reads from
  the hold's status and kind, so rows stored with older words read the same.
  """
  @spec receipt_text(Hold.t()) :: String.t()
  def receipt_text(%Hold{status: :withdrawn, result: result}) when is_binary(result), do: result

  def receipt_text(%Hold{kind: :tool, result: "Allowed in this thread."} = hold),
    do: "Allowed in this thread #{Stamp.at(hold.updated_at)}."

  def receipt_text(%Hold{kind: :tool, result: "Run free let it run."} = hold),
    do: "Run free let it run #{Stamp.at(hold.updated_at)}."

  # An Allow once that ended before a call used it (`Ontic.Holds.end_allowances/2`).
  def receipt_text(%Hold{kind: :tool, result: "Approved, but it did not run." <> _ = ended}),
    do: ended

  def receipt_text(%Hold{kind: :tool, status: :approved, used_at: %DateTime{} = used} = hold),
    do: "Approved #{Stamp.at(hold.updated_at)}. It ran #{Stamp.at(used)}."

  def receipt_text(%Hold{kind: :tool, status: :approved} = hold),
    do: "Approved #{Stamp.at(hold.updated_at)}. It runs once, the next time the agent tries it."

  def receipt_text(%Hold{kind: kind, status: :denied} = hold)
      when kind in [:decision_ask, :routine_proposal] do
    case Regex.run(~r/\ADenied \((.+)\)\.?\z/s, hold.result || "") do
      [_, note] -> "Dismissed #{Stamp.at(hold.updated_at)}: #{note}."
      nil -> "Dismissed #{Stamp.at(hold.updated_at)}."
    end
  end

  def receipt_text(%Hold{status: :denied} = hold) do
    case Regex.run(~r/\ADenied \((.+)\)\.?\z/s, hold.result || "") do
      [_, note] -> "Denied #{Stamp.at(hold.updated_at)}: #{note}."
      nil -> "Denied #{Stamp.at(hold.updated_at)}."
    end
  end

  def receipt_text(%Hold{kind: :draft, status: :sent} = hold) do
    at = Stamp.at(hold.updated_at)

    case sent_as(hold) do
      :drafted -> "Sent #{at}."
      :edited -> "Sent #{at} with your edits."
      :unknown -> "Sent #{at} with your edits from mcpd."
    end
  end

  def receipt_text(%Hold{kind: :draft, status: :failed} = hold),
    do: "Approved #{Stamp.at(hold.updated_at)}, but #{send_failure(hold.result)}"

  # The fact a decision wrote is named for the agent.
  def receipt_text(%Hold{kind: :decision_ask, result: result} = hold) when is_binary(result) do
    words = result |> String.replace(~r/ \(\[\[f-\w+\]\]\)/, "") |> String.trim_trailing(".")
    "#{words} #{Stamp.at(hold.updated_at)}."
  end

  def receipt_text(%Hold{result: result} = hold) when is_binary(result),
    do: "#{String.trim_trailing(result, ".")} #{Stamp.at(hold.updated_at)}."

  def receipt_text(%Hold{status: status}), do: "#{status |> to_string() |> String.capitalize()}."

  # How a sent draft went out: as drafted, with edits mcpd returned (stored
  # as the hold's result), or with edits mcpd did not return, stored as one
  # of these sentences.
  @unknown_edits [
    "Sent with your edits from mcpd.",
    "Sent with your edits from mcpd's inbox; mcpd's audit holds the final text."
  ]

  defp sent_as(%Hold{result: result, payload: payload}) do
    cond do
      payload["edited"] == true and result in [nil, payload["body"]] -> :edited
      result in [nil, payload["body"]] -> :drafted
      result in @unknown_edits -> :unknown
      true -> :edited
    end
  end

  # The text a draft went out with, when their edits in mcpd changed it.
  defp edited_text(%Hold{kind: :draft, status: :sent} = hold),
    do: if(sent_as(hold) == :edited, do: hold.result)

  defp edited_text(_hold), do: nil

  # What failed after their approval, from the sentence the sender stored or,
  # in an older row, mcpd's bare error.
  defp send_failure("You approved it, but " <> rest), do: rest
  defp send_failure(nil), do: "mcpd could not send it."
  defp send_failure(error), do: "mcpd could not send it: #{String.trim_trailing(error, ".")}."

  ## Cross-domain messages

  @doc """
  A cross-domain message waiting on the owner (ontic.attention.cross_domain_object):
  the tray asks "<Sender> wants to message <target>" with the hold's ref
  muted after it, a line with when it was held and the two domains, the
  message, what each answer does, Deny and Allow once. Only eligible
  holds also offer Allow for this session. A settled one shows its receipt and no control.
  """
  attr :hold, Hold, required: true
  attr :pick, :map, default: nil
  attr :fold, :string, default: nil, doc: "on Home, the index row its title folds it back into"

  attr :snooze, :any,
    default: true,
    doc: "what names a peer's hold to the snooze menu, nil for none"

  attr :prefix, :string, default: ""
  attr :down, :boolean, default: false, doc: "its source is out of reach, so its buttons are off"

  attr :remote, :string,
    default: nil,
    doc: "the Waiting on you row id of a peer's hold, whose decisions go to that peer"

  attr :instance, :string, default: nil, doc: "the machine it waits on, tagged in its tray"
  attr :thread, :map, default: nil, doc: "the thread it came from, by name and path"
  attr :project, :string, default: nil, doc: "the project it belongs to, attributed in its tray"
  attr :note, :string, default: nil, doc: "why its buttons are off, on a peer's hold"
  attr :session?, :boolean, default: true
  attr :events_to, :any, default: nil, doc: "the component its taps go to, the page by default"

  attr :chat, :map, default: nil, doc: "what card_chat/1 asks about"

  def cross_domain_object(assigns) do
    %{hold: hold} = assigns
    payload = hold.payload

    assigns =
      assign(assigns,
        pending?: hold.status == :pending,
        asks?: Hold.asking?(hold),
        session?: assigns.session? && payload["crosses_project"] != true,
        id: assigns.prefix <> "cross-" <> hold.ref,
        sender: payload["sender"] || "An agent",
        target: payload["owner_target"] || payload["target"] || "another agent",
        from: domain(payload["sender_domain"]),
        into: domain(payload["target_domain"]),
        text: payload["text"]
      )

    ~H"""
    <section
      id={@id}
      data-status={hold_status(@hold)}
      data-folded={Hold.snoozed?(@hold) and folds?(@id)}
      data-pill={"Allow message to " <> @target}
      class={[
        "max-w-(--o-layout-object) overflow-hidden rounded-obj border bg-raised data-folded:*:border-b-0 data-folded:*:not-first:hidden",
        if(@asks?, do: "border-line-strong shadow-raise", else: "border-line")
      ]}
    >
      <.tray
        id={@id <> "-tray"}
        pick={@pick}
        fold={@fold}
        toggle={@id <> "-toggle"}
        card={@id}
        hold={@hold}
        snooze={@snooze}
      >
        <span class="wrap-anywhere">{Holds.cross_domain_question(@hold)}</span>
        <.ref_after ref={hold_ref(@hold, @instance)} />
        <:lamp>
          <.project_tag :if={@project} id={@id <> "-project"} name={@project} />
          <.peer_place :if={@instance} id={@id} instance={@instance} thread={@thread} />
          <.lamp :if={@asks?} kind="turn" id={@id <> "-lamp"}>Your call</.lamp>
          <.lamp :if={!@asks?} kind={settled_lamp(@hold)}>{settled_word(@hold)}</.lamp>
        </:lamp>
      </.tray>
      <div :if={@pending?} class="grid grid-cols-1 gap-3 px-4 py-3.5">
        <p
          id={@id <> "-sent"}
          class="flex flex-wrap items-center gap-x-1.5 gap-y-1 text-meta text-graphite"
        >
          <.icon name={Ontic.Icons.of(:time)} class="size-3.5 shrink-0" />
          Held {Stamp.at(@hold.inserted_at)} from
          <.domain_tag :if={@from} domain={@from} /><span :if={!@from}>its domain</span>
          to <.domain_tag :if={@into} domain={@into} /><span :if={!@into}>the other</span>
        </p>
        <div :if={@text} class="grid gap-1 rounded-md bg-well px-3 py-2.5">
          <span class="text-caption font-semibold text-graphite">Message</span>
          <p
            id={@id <> "-text"}
            class="max-h-72 min-w-0 overflow-y-auto text-body-sm whitespace-pre-wrap text-ink wrap-anywhere"
            phx-no-format
          >{@text}</p>
        </div>
        <dl class="grid grid-cols-1 overflow-hidden rounded-md border border-line text-meta">
          <div class="flex flex-col gap-0.5 bg-well px-3 py-2 desk:flex-row desk:gap-3">
            <dt class="flex shrink-0 items-center gap-1.5 font-semibold text-ink desk:w-28">
              <.icon name="hero-check-micro" class="size-3.5" /> If you allow
            </dt>
            <dd id={@id <> "-if-allow"} class="min-w-0 text-ink-2 wrap-anywhere">
              {Holds.sentence(@target)} gets it now.
              <%= if @session? do %>
                Allow for this session lets {@sender} message {agents_word(@into)} agents without asking again.
              <% end %>
            </dd>
          </div>
          <div class="flex flex-col gap-0.5 border-t border-line px-3 py-2 desk:flex-row desk:gap-3">
            <dt class="flex shrink-0 items-center gap-1.5 font-semibold text-ink desk:w-28">
              <.icon name="hero-x-mark-micro" class="size-3.5" /> If you deny
            </dt>
            <dd class="min-w-0 text-ink-2 wrap-anywhere">
              Nothing reaches {@target}. {Holds.sentence(@sender)} reads that you said no.
            </dd>
          </div>
        </dl>
        <.card_chat id={@id} chat={@chat} class="-mx-4" />
        <div data-card-foot data-own-words class="grid min-w-0 gap-3">
          <.remote_note id={@id <> "-note"} note={@note} />
          <.own_words id={@id} hold={@hold} remote={@remote} thread={@thread} note_only? />
          <div
            id={@id <> "-controls"}
            data-scope="safe"
            class={controls_class(if(@session?, do: 2, else: 1))}
          >
            <.button
              id={@id <> "-deny"}
              type="button"
              safe
              phx-target={@events_to}
              {click(@remote, "deny", %{"phx-click" => "deny", "phx-value-hold" => @hold.id})}
              disabled={@down}
              class="min-w-0 max-desk:px-2 max-desk:whitespace-normal"
            >
              Deny
            </.button>
            <.button
              :if={@session?}
              id={@id <> "-allow-session"}
              type="button"
              safe
              phx-target={@events_to}
              {click(@remote, "allow_session", %{"phx-click" => "allow_session", "phx-value-hold" => @hold.id})}
              disabled={@down}
              class="min-w-0 max-desk:px-2 max-desk:whitespace-normal"
            >
              Allow for this session
            </.button>
            <.button
              id={@id <> "-allow-once"}
              type="button"
              intent={:irreversible}
              phx-target={@events_to}
              {click(@remote, "allow_once", %{"phx-click" => "allow_once", "phx-value-hold" => @hold.id})}
              disabled={@down}
              class="col-span-full min-w-0 max-desk:whitespace-normal"
            >
              Allow once
            </.button>
          </div>
        </div>
      </div>
      <.receipt :if={!@pending?} id={@id <> "-receipt"} hold={@hold} />
    </section>
    """
  end

  ## Move into project

  @doc """
  The Move into project card (ontic.web.threads.req.move_card), where the
  plain chat agent's `thread.propose_project` call ran: an object in the
  frame, shaped like `cross_domain_object/1`. Its tray names the move with
  the project's glyph and the orange "Your call" lamp, its line is the
  agent's reason, and its facts are the project, its domain, and the repo
  and new branch the thread runs on. Move into the project is
  `:reversible` and Stay here `:tertiary`, full width on the phone. A
  project with no repo reads Attach. When the thread's profile is off,
  a `<.refusal>` says so, naming the thread's profile
  and the way out, and up to three other profiles, each by its harness
  mark and profile tag, replace the Move button. A move that fails for
  another reason says so in the card and keeps the Move button. Then it
  reads setting up, the setup's failure with Retry and Diagnose, or the
  receipt: Moved only when the yes filed the thread under the project,
  else Stayed, Replaced by a newer ask, or Closed.
  """
  attr :entry, :map, required: true
  attr :events_to, :any, default: nil, doc: "the component that takes its answers, else the page"

  def move_card(%{entry: %{status: :gone}} = assigns) do
    ~H"""
    <p id={@entry.id} data-entry="proposal" class="text-meta text-graphite">
      This ask to move the thread is gone.
    </p>
    """
  end

  def move_card(assigns) do
    entry = assigns.entry
    name = entry.project.name

    assigns =
      assign(assigns,
        id: entry.id,
        name: name,
        pending?: entry.status == :pending,
        verb: if(entry.repo, do: "Move into", else: "Attach to")
      )

    ~H"""
    <section
      id={@id}
      data-entry="proposal"
      data-status={@entry.status}
      data-pill={@pending? && "Move this thread into " <> @name}
      class={[
        "max-w-(--o-layout-object) overflow-hidden rounded-obj border bg-raised data-folded:*:border-b-0 data-folded:*:not-first:hidden",
        if(@pending?, do: "border-line-strong shadow-raise", else: "border-line")
      ]}
    >
      <header class="flex items-start gap-2 border-b border-line bg-tray px-4 py-2.5 desk:items-center">
        <Glyphs.kind_glyph kind={:project} class="mt-0.5 size-4 shrink-0 text-icon desk:mt-0" />
        <div class={tray_stack_class()}>
          <b id={@id <> "-title"} class="line-clamp-2 min-w-0 text-body font-semibold desk:flex-1">
            Move this thread into {@name}
          </b>
          <span class="flex shrink-0 items-center gap-2">
            <.lamp :if={@pending?} kind="turn" variant={:pill} id={@id <> "-lamp"}>
              Your call
            </.lamp>
            <.lamp :if={@entry.status == :setting_up} kind="live" variant={:text}>
              <.spinner size="sm" /> Setting up the worktree
            </.lamp>
            <.lamp :if={@entry.status == :moved} kind="done" variant={:pill}>Moved</.lamp>
            <.lamp :if={@entry.status == :stayed} kind="quiet">Stayed</.lamp>
            <.lamp :if={@entry.status == :replaced} kind="quiet">Replaced</.lamp>
            <.lamp :if={@entry.status == :closed} kind="quiet">Closed</.lamp>
          </span>
        </div>
      </header>
      <div :if={@pending?} class="grid grid-cols-1 gap-3 px-4 py-3.5">
        <p :if={@entry.reason} id={@id <> "-reason"} class="line-clamp-2 text-body-sm text-ink-2">
          {@entry.reason}
        </p>
        <dl id={@id <> "-facts"} class="flex flex-wrap items-center gap-x-3 gap-y-1.5 text-meta">
          <dt class="sr-only">Project</dt>
          <dd class="font-semibold text-ink">{@name}</dd>
          <dt class="sr-only">Domain</dt>
          <dd><.domain_tag domain={@entry.project.domain} /></dd>
          <dt :if={@entry.repo} class="sr-only">Repo and branch</dt>
          <dd :if={@entry.repo} class="font-mono text-caption text-ink-2 wrap-anywhere">
            {@entry.repo} · <span class="text-graphite">{@entry.branch}</span>
          </dd>
        </dl>
        <p :if={!@entry.repo} class="text-meta text-graphite">
          {@name} has no repo, so this thread moves without a worktree.
        </p>
        <.refusal :if={@entry.refusal} id={@id <> "-refusal"}>
          <span phx-no-format><%= if @entry.current do %>This thread runs on <.harness_name harness={@entry.current.harness} /> <span class="whitespace-nowrap"><.profile_tag profile={@entry.current.profile} domain={@entry.current.domain} class="pr-0" />.</span> <% end %>{@entry.refusal} {if(@entry.choices == [], do: "No profile here may run it, so it stays for now.", else: "Pick a profile below to move it.")}</span>
        </.refusal>
        <.refusal :if={@entry.notice} id={@id <> "-notice"}>{@entry.notice}</.refusal>
        <div
          id={@id <> "-controls"}
          class="grid grid-cols-1 gap-2 desk:flex desk:flex-wrap desk:justify-end"
        >
          <.button
            id={@id <> "-stay"}
            type="button"
            intent={:tertiary}
            phx-click="decline_move"
            phx-target={@events_to}
            phx-value-id={@entry.item_id}
            class="max-desk:w-full"
          >
            Stay here
          </.button>
          <%= if @entry.refusal do %>
            <.button
              :for={choice <- @entry.choices}
              id={"#{@id}-on-#{choice.harness}-#{choice.profile}"}
              type="button"
              intent={:reversible}
              phx-click="accept_move"
              phx-target={@events_to}
              phx-value-id={@entry.item_id}
              phx-value-pair={"#{choice.harness}:#{choice.profile}"}
              aria-label={"Move on #{harness_text(choice.harness)}, #{choice.profile}"}
              class="gap-1.5 max-desk:w-full"
            >
              Move on <.harness_name harness={choice.harness} />
              <.profile_tag profile={choice.profile} domain={choice.domain} />
            </.button>
          <% else %>
            <.button
              id={@id <> "-accept"}
              type="button"
              intent={:reversible}
              phx-click="accept_move"
              phx-target={@events_to}
              phx-value-id={@entry.item_id}
              class="max-desk:w-full"
            >
              {@verb} {@name}
            </.button>
          <% end %>
        </div>
      </div>
      <div :if={@entry.status == :failed} class="px-4 py-3.5">
        <.failure
          id={@id <> "-failure"}
          linked={@entry[:linked] != nil}
          failure={
            Ontic.Diagnose.failure(
              what: "Setting up the worktree for a thread moved into #{@name}",
              error: @entry.error,
              records: [{"Proposal", @entry.item_id}],
              modules: ["Ontic.Threads.Move", "Ontic.Jobs.WorktreeCreate"]
            )
          }
        >
          {@entry.error || "The worktree could not be set up."}
          <:retry>
            <.button
              id={@id <> "-retry"}
              type="button"
              size="sm"
              phx-click="retry_move"
              phx-value-id={@entry.item_id}
            >
              Retry
            </.button>
          </:retry>
        </.failure>
      </div>
      <p
        :if={@entry.status in [:moved, :stayed, :replaced, :closed]}
        id={@id <> "-receipt"}
        class="flex items-start gap-2 px-4 py-3 text-body-sm text-ink-2"
      >
        <.icon
          name={if(@entry.status == :moved, do: "hero-check-micro", else: "hero-minus-circle-micro")}
          class="mt-0.5 size-4 shrink-0 text-icon"
        />
        <span class="min-w-0 flex-1">{move_receipt(@entry)}</span>
      </p>
    </section>
    """
  end

  defp move_receipt(%{status: :stayed, settled_at: at}),
    do: "You kept this thread here #{Stamp.at(at)}."

  defp move_receipt(%{status: :replaced, settled_at: at}),
    do: "A newer ask replaced this one #{Stamp.at(at)}."

  defp move_receipt(%{status: :closed, settled_at: at}),
    do: "This ask closed #{Stamp.at(at)} without a move."

  defp move_receipt(%{repo: nil, settled_at: at, project: project}),
    do: "Attached to #{project.name} #{Stamp.at(at)}."

  defp move_receipt(%{settled_at: at, project: project, branch: branch}),
    do: "Moved into #{project.name} #{Stamp.at(at)}. It runs in #{branch}."

  defp domain("work"), do: :work
  defp domain("personal"), do: :personal
  defp domain(_other), do: nil

  defp agents_word(nil), do: "those"
  defp agents_word(domain), do: String.downcase(domain_word(domain))

  ## Holds

  @doc """
  A held tool call (C3's holds) or an agent's held field change: the tray
  "Hold: <what it holds>" (its class, else the command it would run, or the
  change) with its ref muted after it (ids go after meaning), the exact
  command and where it runs, and Deny and Approve while it waits; its
  receipt once decided.
  """
  attr :hold, Hold, required: true
  attr :who, :string, required: true
  attr :pick, :map, default: nil
  attr :fold, :string, default: nil, doc: "on Home, the index row its title folds it back into"

  attr :snooze, :any,
    default: true,
    doc: "what names a peer's hold to the snooze menu, nil for none"

  attr :prefix, :string, default: ""
  attr :down, :boolean, default: false, doc: "its source is out of reach, so its buttons are off"

  attr :remote, :string,
    default: nil,
    doc: "the Waiting on you row id of a peer's hold, whose decisions go to that peer"

  attr :instance, :string, default: nil, doc: "the machine it waits on, tagged in its tray"
  attr :thread, :map, default: nil, doc: "the thread it came from, by name and path"
  attr :project, :string, default: nil, doc: "the project it belongs to, attributed in its tray"
  attr :note, :string, default: nil, doc: "why its buttons are off, on a peer's hold"
  attr :events_to, :any, default: nil, doc: "the component its taps go to, the page by default"

  attr :chat, :map, default: nil, doc: "what card_chat/1 asks about"

  def hold_object(assigns) do
    assigns =
      assign(assigns,
        pending?: assigns.hold.status == :pending,
        asks?: Hold.asking?(assigns.hold),
        id: assigns.prefix <> "hold-" <> assigns.hold.ref,
        change?: assigns.hold.kind == :field_change,
        what: held_what(assigns.hold),
        server: Holds.thread_server(assigns.hold)
      )

    ~H"""
    <section
      id={@id}
      data-status={hold_status(@hold)}
      data-folded={Hold.snoozed?(@hold) and folds?(@id)}
      data-pill={hold_pill(@hold, @what)}
      class={[
        "max-w-(--o-layout-object) overflow-hidden rounded-obj border bg-raised data-folded:*:border-b-0 data-folded:*:not-first:hidden",
        if(@asks?, do: "border-line-strong shadow-raise", else: "border-line")
      ]}
    >
      <.tray
        id={@id <> "-tray"}
        pick={@pick}
        fold={@fold}
        toggle={@id <> "-toggle"}
        card={@id}
        hold={@hold}
        snooze={@snooze}
      >
        Hold: <span class="wrap-anywhere">{@what}</span>
        <.ref_after ref={hold_ref(@hold, @instance)} />
        <:lamp>
          <.project_tag :if={@project} id={@id <> "-project"} name={@project} />
          <.peer_place :if={@instance} id={@id} instance={@instance} thread={@thread} />
          <.lamp :if={@asks?} kind="turn">Your call</.lamp>
          <.lamp :if={!@asks?} kind={settled_lamp(@hold)}>{settled_word(@hold)}</.lamp>
        </:lamp>
      </.tray>
      <div :if={@pending?} class="grid grid-cols-1 gap-3 px-4 py-3.5">
        <p id={@id <> "-asked"} class="flex items-start gap-1.5 text-meta text-graphite">
          <.icon name={Ontic.Icons.of(:time)} class="mt-0.5 size-3.5 shrink-0" />
          {@who} {if(@change?, do: "asked", else: "tried to run it")} {Stamp.at(@hold.inserted_at)}.
        </p>
        <code
          :if={!@change?}
          id={@id <> "-command"}
          class={[
            "rounded-md bg-well px-3 py-2.5 font-mono text-code whitespace-pre-wrap text-ink",
            if(own_call?(@hold), do: "wrap-anywhere", else: "break-all"),
            long?(@hold) && "max-h-48 overflow-hidden"
          ]}
          phx-no-format
        >{@hold.payload["command"] || @hold.target}</code>
        <.button
          :if={!@change? and long?(@hold)}
          id={@id <> "-whole"}
          aria-label="Show all of it"
          type="button"
          intent={:tertiary}
          size="sm"
          safe
          phx-click={JS.remove_class("max-h-48 overflow-hidden", to: "##{@id}-command") |> JS.hide()}
          class="-mt-1 justify-self-start"
        >
          Show all
        </.button>
        <.hidden_part :if={!@change?} id={@id} hold={@hold} />
        <p :if={@hold.payload["cwd"]} class="text-meta text-graphite wrap-anywhere">
          In {@hold.payload["cwd"]}.
        </p>
        <p :if={@server} id={@id <> "-thread"} class="text-meta text-pretty text-graphite">
          Allow in this thread lets every tool of
          <span class="font-mono wrap-anywhere">{@server}</span>
          run without asking until you take it back in Session info.
        </p>
        <.card_chat id={@id} chat={@chat} class="-mx-4" />
        <div data-card-foot data-own-words class="grid min-w-0 gap-3">
          <.remote_note id={@id <> "-note"} note={@note} />
          <.own_words id={@id} hold={@hold} remote={@remote} thread={@thread} note_only? />
          <div
            id={@id <> "-controls"}
            data-scope="safe"
            class={controls_class(if(@server, do: 2, else: 1))}
          >
            <.button
              id={@id <> "-deny"}
              type="button"
              intent={deny_intent(@hold)}
              safe
              phx-target={@events_to}
              {click(@remote, "deny", %{"phx-click" => "deny", "phx-value-hold" => @hold.id})}
              disabled={@down}
              class="max-desk:flex-1"
            >
              Deny
            </.button>
            <.button
              :if={@server}
              id={@id <> "-allow-session"}
              type="button"
              safe
              phx-target={@events_to}
              {click(@remote, "allow_session", %{"phx-click" => "allow_session", "phx-value-hold" => @hold.id})}
              disabled={@down}
              class="min-w-0 max-desk:px-2 max-desk:whitespace-normal"
            >
              Allow in this thread
            </.button>
            <.button
              id={@id <> "-approve"}
              type="button"
              intent={approve_intent(@hold)}
              safe
              phx-target={@events_to}
              {click(@remote, "approve", %{"phx-click" => "approve", "phx-value-hold" => @hold.id})}
              disabled={@down}
              class={if(@server, do: "col-span-full", else: "max-desk:flex-1")}
            >
              {if @server, do: "Allow once", else: "Approve"}
            </.button>
          </div>
        </div>
      </div>
      <.receipt :if={!@pending?} id={@id <> "-receipt"} hold={@hold} />
    </section>
    """
  end

  attr :id, :string, required: true
  attr :hold, Hold, required: true

  defp hidden_part(assigns) do
    assigns = assign(assigns, line: Holds.hidden_part(assigns.hold))

    ~H"""
    <p :if={@line} id={@id <> "-hidden"} class="text-meta text-pretty text-ink-2">{@line}</p>
    """
  end

  # What a call to one of the program's own servers would send can be a whole letter.
  # The card cuts it, and one tap shows the rest (ontic.runtime.own_servers.asks).
  defp long?(%Hold{payload: %{"command" => "" <> text}} = hold),
    do: own_call?(hold) and (String.length(text) > 500 or length(String.split(text, "\n")) > 8)

  defp long?(_hold), do: false

  defp own_call?(hold), do: match?(%Hold{class: nil, tool: "mcp__" <> _}, hold)

  # What a hold holds, in words: the change a field change makes, its
  # class, else the command or target it would run, as its Waiting on you
  # row names it.
  defp held_what(%Hold{kind: :field_change} = hold), do: Holds.change_words(hold)

  defp held_what(%Hold{class: nil, tool: "mcp__" <> _, payload: %{"command" => call}}),
    do: call |> String.split("\n", parts: 2) |> hd()

  defp held_what(%Hold{class: nil} = hold),
    do: hold.target || hold.payload["command"] || "a held call"

  defp held_what(%Hold{class: class}), do: Holds.class_label(class)

  # The ask pill's words for a hold: what Approve does.
  defp hold_pill(%Hold{kind: :field_change}, what), do: Holds.sentence(what)
  defp hold_pill(_hold, what), do: "Approve " <> what

  @doc """
  What a question is about, on its card: each picture, page, text, widget and chart as a tile
  that opens it large (`OnticWeb.AboutSheet`), and each link as a button. A file without a copy
  that may be there after all has a tile too.
  """
  attr :id, :string, required: true
  attr :hold, Hold, required: true
  attr :remote, :string, default: nil, doc: "the row id of a peer's hold"

  attr :instance, :string,
    default: nil,
    doc: "the machine that keeps the copies, on a peer's hold"

  attr :down, :boolean, default: false, doc: "its buttons are off, as while its machine is away"
  attr :thread, :map, default: nil, doc: "the thread of a peer's hold"

  def about_tiles(assigns) do
    # The tiles first, then the links, then what is missing.
    items =
      assigns.hold
      |> About.items()
      |> Enum.with_index()
      |> Enum.sort_by(fn {item, _n} ->
        cond do
          About.opens?(item) -> 0
          About.gone?(item) -> 2
          true -> 1
        end
      end)

    # A small picture that is kept here shows while its machine is away.
    away? = assigns.down and assigns.instance != nil

    assigns = assign(assigns, items: items, away?: away?)

    ~H"""
    <ul :if={@items != []} id={@id <> "-about"} aria-label="About" class="flex flex-wrap gap-2">
      <li
        :for={{item, n} <- @items}
        class={["min-w-0 max-w-full", About.gone?(item) && !About.opens?(item) && "basis-full"]}
      >
        <.about_tile
          id={"#{@id}-about-#{n}"}
          hold={@hold}
          item={item}
          label={About.label(item, About.items(@hold))}
          n={n}
          remote={@remote}
          place={place(assigns)}
          opens?={About.opens?(item)}
          there={About.stays?(item) && @instance && @thread[:path]}
          instance={@instance}
          away={@away? && not Remote.small_kept?(item["id"] || "") && @instance}
          file={%{id: item["id"], name: item["name"], mime: item["mime"] || "", instance: @instance}}
        />
      </li>
    </ul>
    """
  end

  # Where a linked machine keeps a settled one, which no list here names any more.
  defp place(%{instance: "" <> _ = name, thread: %{slug: "" <> _ = slug}, hold: hold})
       when hold.status != :pending,
       do: %{instance: name, thread: slug, ref: hold.ref}

  defp place(_waits_or_here), do: nil

  defp about_tile(%{item: %{"kind" => "link"}} = assigns) do
    ~H"""
    <.button
      id={@id}
      href={@item["url"]}
      target="_blank"
      rel="noopener noreferrer"
      size="sm"
      class="min-w-0 max-w-full"
    >
      <.icon name="hero-arrow-top-right-on-square-mini" class="size-4 shrink-0" />
      <span class="truncate">{@item["name"]}</span>
    </.button>
    """
  end

  # A page of Ontic opens in this window, on the machine it is on.
  defp about_tile(%{item: %{"kind" => "page"}} = assigns) do
    assigns = assign(assigns, place: PageLinks.place(assigns.item["page"], assigns.instance))

    ~H"""
    <.button
      :if={match?({:ok, _href}, @place)}
      id={@id}
      navigate={elem(@place, 1)}
      size="sm"
      class="min-w-0 max-w-full"
    >
      <.icon name="hero-arrow-right-mini" class="size-4 shrink-0" />
      <span class="truncate">{@item["name"]}</span>
    </.button>
    <p :if={!match?({:ok, _href}, @place)} id={@id} class="py-1 text-meta text-graphite wrap-anywhere">
      {@item["name"]}: not reachable from here.
    </p>
    """
  end

  defp about_tile(%{item: %{"kind" => "gone"}, opens?: false} = assigns) do
    ~H"""
    <div class="flex flex-wrap items-center gap-x-3 gap-y-1">
      <p id={@id} class="py-1 text-meta text-graphite wrap-anywhere">{About.missing(@item)}</p>
      <.button :if={@there} id={@id <> "-there"} navigate={@there} size="sm">
        Open thread on {@instance}
      </.button>
    </div>
    """
  end

  # As in a thread, an SVG never draws on the page.
  defp about_tile(%{item: %{"mime" => "image/svg+xml"}} = assigns) do
    ~H"""
    <.button
      id={@id}
      href={Attachments.href(@file)}
      download={@item["name"]}
      size="sm"
      class="min-w-0 max-w-full"
    >
      <.icon name="hero-arrow-down-tray-mini" class="size-4 shrink-0" />
      <span class="truncate">{@item["name"]}</span>
    </.button>
    """
  end

  defp about_tile(assigns) do
    ~H"""
    <.button
      id={@id}
      type="button"
      aria-haspopup="dialog"
      aria-label={"Open " <> @label}
      phx-click={OnticWeb.AboutSheet.open(@remote || @hold.id, @n, @id, @place)}
      data-image={@item["kind"] == "image" && !@away && Attachments.href(@file)}
      data-image-name={@item["name"]}
      class="h-auto! w-36 flex-col items-stretch gap-0 overflow-hidden p-0 px-0!"
    >
      <OnticWeb.LinkedPlace.small
        :if={@item["kind"] == "image" and !@away}
        id={@id <> "-small"}
        src={Attachments.href(@file) <> "?thumb=1"}
      />
      <span
        :if={@item["kind"] == "image" and @away}
        class="grid h-20 place-items-center bg-well px-2 text-center text-meta text-graphite whitespace-normal wrap-anywhere"
      >
        {@away} is away
      </span>
      <span :if={@item["kind"] != "image"} class="grid h-20 place-items-center bg-well">
        <.icon
          name={about_icon(@item["kind"])}
          class="size-6 text-icon"
        />
      </span>
      <span class="border-t border-line px-2 py-1.5 text-left text-meta whitespace-normal">
        <span class="line-clamp-2 wrap-anywhere">{@label}</span>
      </span>
    </.button>
    """
  end

  defp about_icon("chart"), do: "hero-chart-bar"
  defp about_icon("html"), do: "hero-window"
  defp about_icon(_file), do: "hero-document-text"

  ## The one line of a waiting thing in its thread

  @doc """
  What a thread's marker and the workbench's list say of a hold's entry, or of a linked
  machine's row, in a few words (ontic.web.threads.req.workbench). `key` names it to the
  page, `id` is the DOM id of its marker.
  """
  @spec brief(map()) :: map()
  def brief(%Row{data: data} = row) do
    hold = data[:hold] || get_in(data, [:signoff, :hold])
    peer = "object-peer-#{data.instance}--"

    base =
      if match?(%Hold{}, hold),
        do: hold_brief(hold, row.who[:name] || "An agent"),
        else: %{
          title: row.title,
          line: row.who[:name] || "An agent",
          pill: row.title,
          status: :pending,
          asks?: true,
          icon: "hero-minus-mini",
          state: "Your call",
          at: row.at
        }

    id = if row.kind in [:draft, :other], do: "object-" <> row.id, else: card_id(hold, peer)

    Map.merge(base, %{key: row.id, id: id || "object-" <> row.id, at: base.at || row.at, row: row})
  end

  def brief(%{hold: %Hold{} = hold} = entry) do
    hold
    |> hold_brief(entry[:who])
    |> Map.merge(%{key: hold.id, id: card_id(hold, entry[:prefix] || ""), entry: entry})
  end

  defp card_id(%Hold{kind: kind, ref: ref}, prefix) do
    prefix <>
      case kind do
        :ask -> "ask-"
        :question -> "question-"
        :draft -> "signoff-"
        :cross_domain -> "cross-"
        :decision_ask -> "decision-ask-"
        :routine_proposal -> "routine-proposal-"
        _held -> "hold-"
      end <> ref
  end

  defp card_id(_none, _prefix), do: nil

  defp hold_brief(hold, who) do
    asks? = Hold.asking?(hold)
    {title, line, pill} = hold_words(hold)
    settled = if asks? or Hold.snoozed?(hold), do: nil, else: settled_line(hold)

    %{
      title: title,
      mono?: is_nil(settled) and Holds.terminal(hold) != nil,
      terminal: if(asks?, do: Holds.terminal(hold)),
      line: one_line(settled || line || who),
      pill: pill,
      status: hold_status(hold),
      asks?: asks?,
      icon: brief_icon(hold),
      state: brief_state(hold, asks?),
      at: hold.inserted_at
    }
  end

  defp brief_icon(hold) do
    cond do
      Hold.snoozed?(hold) -> Ontic.Icons.of(:snooze, :mini)
      waiting_word(hold) -> Ontic.Icons.of(:queued, :mini)
      Hold.answered?(hold) or hold.status in [:approved, :sent] -> "hero-check-mini"
      true -> "hero-minus-mini"
    end
  end

  defp brief_state(%Hold{kind: :draft}, true), do: "Sign off"
  defp brief_state(_hold, true), do: "Your call"
  defp brief_state(%Hold{kind: :draft} = hold, false), do: draft_word(hold)

  defp brief_state(%Hold{kind: kind} = hold, false) when kind in [:question, :decision_ask] do
    cond do
      Hold.snoozed?(hold) or waiting_word(hold) != nil -> settled_word(hold)
      Hold.answered?(hold) or hold.status == :approved -> "Answered"
      true -> decided_word(hold)
    end
  end

  defp brief_state(hold, false), do: settled_word(hold)

  defp settled_line(%Hold{kind: :decision_ask, answer: %{"choice" => _}} = hold),
    do: kept_words(hold)

  defp settled_line(%Hold{kind: :question, status: :approved} = hold) do
    answers = hold.payload["answers"] || %{}
    Enum.map_join(Holds.questions(hold), ", ", &answered(&1, answers))
  end

  defp settled_line(%Hold{kind: :question} = hold), do: question_receipt_text(hold)
  defp settled_line(hold), do: receipt_text(hold)

  # The title, the line under it while it waits, and the words of the pill.
  defp hold_words(%Hold{kind: :ask} = hold) do
    words = "Allow " <> Holds.ask_words(hold)
    {words, receipt_target(hold), words}
  end

  defp hold_words(%Hold{kind: :question} = hold) do
    questions = Holds.questions(hold)
    words = question_words(hold.status, questions)
    {words, with([%{"question" => text} | _] <- questions, do: plain(text)), words}
  end

  defp hold_words(%Hold{kind: :draft} = hold),
    do: {draft_pill(hold), hold.payload["body"], "Review the " <> draft_pill(hold, :lower)}

  defp hold_words(%Hold{kind: :cross_domain, payload: payload}) do
    words =
      "Allow message to " <> (payload["owner_target"] || payload["target"] || "another agent")

    {words, payload["text"], words}
  end

  defp hold_words(%Hold{kind: :decision_ask, payload: payload} = hold) do
    topic = non_empty_text(payload["topic"]) || non_empty_text(hold.target) || "Decision needed"
    {topic, plain(About.words(payload["question"] || "", hold)), "Decide " <> topic}
  end

  defp hold_words(%Hold{kind: :routine_proposal, payload: payload} = hold) do
    name = non_empty_text(payload["name"]) || non_empty_text(hold.target) || "Proposed routine"
    {name, plain(payload["reason"]), "Approve " <> name}
  end

  # A line break shows, or two commands would read as one wrong one.
  defp hold_words(
         %Hold{kind: :tool, payload: %{"terminal" => "" <> _, "command" => "" <> command}} = hold
       ) do
    title = Holds.terminal(hold).title
    line = command |> String.split("\n", trim: true) |> Enum.join(" ↵ ")
    {title, line, "Allow a command in " <> title}
  end

  defp hold_words(hold) do
    what = held_what(hold)
    # A class of call is words, and a call is itself.
    title = if hold.class || hold.kind == :field_change, do: Holds.sentence(what), else: what
    {title, hold.payload["command"] || receipt_target(hold), hold_pill(hold, what)}
  end

  # One line has no room for an agent's lists, bold and links.
  defp plain("" <> _ = text), do: OnticWeb.Markdown.plain(text)
  defp plain(_none), do: nil

  defp one_line(text) when is_binary(text) do
    case text |> String.slice(0, 200) |> String.split() |> Enum.join(" ") do
      "" -> nil
      line -> line
    end
  end

  defp one_line(_none), do: nil

  @doc """
  A hold's place in its thread: one line of a fixed height, waiting or answered, so an answer
  moves nothing. A tap anywhere on it opens the hold in the workbench beside the thread
  (`OnticWeb.ThreadPanel`), which also lights the marker of the one it shows.
  """
  attr :brief, :map, required: true, doc: "brief/1's"

  def object_marker(assigns) do
    ~H"""
    <section
      id={@brief.id}
      data-status={@brief.status}
      data-pill={@brief.pill}
      data-marker={@brief.key}
      class={[
        "h-13 max-w-(--o-layout-object) scroll-mt-4 rounded-obj border bg-raised max-desk:h-(--o-row-lg)",
        if(@brief.asks?, do: "border-line-strong", else: "border-line")
      ]}
    >
      <button
        id={@brief.id <> "-marker"}
        type="button"
        data-control
        aria-controls="thread-workbench"
        phx-click={OnticWeb.ThreadPanel.open(@brief.key, @brief[:terminal] != nil)}
        class={[
          "flex size-full min-w-0 cursor-pointer items-center gap-3 rounded-obj px-3 text-left hover:bg-hover",
          current_bar(:row),
          "current:before:inset-y-3!"
        ]}
      >
        <.brief_words brief={@brief} />
      </button>
    </section>
    """
  end

  @doc """
  What a marker and a row of the workbench's list hold: a tile, two lines, the state. With
  `mono?` in the brief its second line is a command.
  """
  attr :brief, :map, required: true

  def brief_words(assigns) do
    ~H"""
    <span
      aria-hidden="true"
      class={[
        "grid size-7.5 shrink-0 place-items-center rounded-md",
        if(@brief.asks?, do: "bg-turn-wash", else: "bg-well")
      ]}
    >
      <i :if={@brief.asks?} class="size-2 rotate-45 rounded-2xs bg-turn-ink"></i>
      <.icon
        :if={!@brief.asks?}
        name={@brief.icon}
        class="size-4 text-graphite"
      />
    </span>
    <span class="grid min-w-0 flex-1">
      <span class="truncate text-body-sm leading-body-sm font-semibold text-ink">{@brief.title}</span>
      <span
        :if={@brief.line}
        class={["truncate text-meta text-graphite", @brief[:mono?] && "font-mono"]}
      >
        {@brief.line}
      </span>
    </span>
    <span
      data-state-words={if @brief.asks?, do: "asks", else: "done"}
      class={[
        "max-w-2/5 shrink-0 truncate text-meta font-semibold",
        if(@brief.asks?, do: "text-turn-ink", else: "text-graphite")
      ]}
    >
      {@brief.state}
    </span>
    <.icon
      name="hero-chevron-right-micro"
      class="size-4 shrink-0 text-icon in-data-rail:hidden max-desk:hidden"
    />
    """
  end

  ## Inline decision asks and routine proposals

  @doc """
  Inline thread object for a durable `:decision_ask` hold (`decisions.ask`):
  renders the topic, question, impact, recommendation, option summaries,
  choice buttons (`answer_decision_ask`), and `Dismiss` (`deny_hold`). Once settled it has
  its receipt, and under it what was asked with all options and the chosen one marked. With `pinned` its choices are drawn by
  `pinned_choices/1` outside the card, and a long impact folds on the phone.
  """
  attr :hold, Hold, required: true
  attr :who, :string, required: true
  attr :pick, :map, default: nil
  attr :fold, :string, default: nil
  attr :prefix, :string, default: ""
  attr :pinned, :boolean, default: false, doc: "its choices stand outside the card"
  attr :down, :boolean, default: false, doc: "its machine is out of reach, so its buttons are off"
  attr :away, :boolean, default: false, doc: "its machine is away, and an answer waits for it"
  attr :remote, :string, default: nil, doc: "the row id of a peer's hold, whose answer goes there"
  attr :instance, :string, default: nil, doc: "the machine it waits on, tagged in its tray"
  attr :thread, :map, default: nil, doc: "the thread it came from, by name and path"
  attr :project, :string, default: nil, doc: "the project it belongs to, attributed in its tray"
  attr :note, :string, default: nil, doc: "why its buttons are off, on a peer's hold"
  attr :events_to, :any, default: nil, doc: "the component its taps go to, the page by default"
  attr :takes_words, :boolean, default: true, doc: "its machine takes a note after the answer"

  attr :snooze, :any,
    default: true,
    doc: "what names a peer's hold to the snooze menu, nil for none"

  attr :chat, :map, default: nil, doc: "what card_chat/1 asks about"

  def decision_ask_object(assigns) do
    %{hold: hold} = assigns
    payload = hold.payload || %{}

    impact = non_empty_text(payload["impact"] || payload[:impact])

    topic =
      non_empty_text(payload["topic"] || payload[:topic]) ||
        non_empty_text(hold.target) ||
        hold.ref ||
        "Decision needed"

    assigns =
      assign(assigns,
        pending?: hold.status == :pending,
        answered?: Hold.answered?(hold),
        asks?: Hold.asking?(hold),
        unread?: assigns.down or assigns.away,
        id: assigns.prefix <> "decision-ask-" <> hold.ref,
        topic: topic,
        question: non_empty_text(payload["question"] || payload[:question]),
        impact: impact,
        folds?: assigns.pinned and String.length(impact || "") > @impact_chars,
        recommendation: recommendation(hold),
        options: decision_options(hold)
      )

    ~H"""
    <section
      id={@id}
      data-status={hold_status(@hold)}
      data-folded={Hold.snoozed?(@hold) and folds?(@id)}
      data-pill={"Decide " <> @topic}
      class={[
        "max-w-(--o-layout-object) overflow-hidden rounded-obj border bg-raised data-folded:*:border-b-0 data-folded:*:not-first:hidden",
        if(@asks?, do: "border-line-strong shadow-raise", else: "border-line")
      ]}
    >
      <.tray
        id={@id <> "-tray"}
        pick={@pick}
        fold={@fold}
        toggle={@id <> "-toggle"}
        card={@id}
        hold={@hold}
        snooze={@snooze}
        whole
      >
        <span class="wrap-anywhere">{@topic}</span> <.ref_after ref={hold_ref(@hold, @instance)} />
        <:lamp>
          <.project_tag :if={@project} id={@id <> "-project"} name={@project} />
          <.peer_place :if={@instance} id={@id} instance={@instance} thread={@thread} />
          <.lamp :if={@asks?} kind="turn" id={@id <> "-lamp"}>Decision</.lamp>
          <.lamp :if={!@asks?} kind={settled_lamp(@hold)}>{settled_word(@hold)}</.lamp>
        </:lamp>
      </.tray>
      <div :if={@pending?} class="grid grid-cols-1 gap-3 px-4 py-3.5">
        <.decision_prompt {prompt(assigns)} />
        <ul
          :if={Enum.any?(@options, & &1.summary)}
          id={@id <> "-summaries"}
          class="grid gap-1 text-meta text-graphite"
        >
          <li
            :for={opt <- @options}
            :if={opt.summary}
            class="whitespace-pre-line wrap-anywhere"
            phx-no-format
          ><strong class="font-semibold text-ink-2">{opt.label}</strong> · <.line_words text={opt.summary} from={@hold.instance} /></li>
        </ul>
        <ThreadTrustComponents.act_lines id={@id} options={@options} />
        <ThreadTrustComponents.act_refused id={@id} hold={@hold} />
        <.answer_kept
          :if={@answered?}
          id={@id <> "-answered"}
          answer={@hold.answer}
          doing={doing(@hold, @options)}
          undo={if @remote, do: %{row: @remote}, else: %{id: @hold.id}}
        />
        <.own_words
          :if={@answered? and @takes_words}
          id={@id <> "-after"}
          hold={@hold}
          remote={@remote}
          thread={@thread}
          after?
        />
        <.card_chat :if={!@answered?} id={@id} chat={@chat} class={["-mx-4", @pinned && "-mb-3.5"]} />
        <div
          :if={!@pinned and !@answered?}
          data-card-foot
          data-own-words
          class="grid min-w-0 gap-3"
        >
          <.decision_choices
            id={@id}
            thread={@thread}
            hold={@hold}
            options={@options}
            down={@down}
            away={@away}
            remote={@remote}
            note={@note}
            events_to={@events_to}
          />
        </div>
      </div>
      <.receipt :if={!@pending?} id={@id <> "-receipt"} hold={@hold} />
      <div
        :if={!@pending?}
        id={@id <> "-prompt"}
        class="grid grid-cols-1 gap-3 border-t border-line px-4 py-3.5"
      >
        <.decision_prompt {prompt(assigns)} />
        <.settled_options id={@id <> "-options"} hold={@hold} options={@options} remote={@remote} />
      </div>
    </section>
    """
  end

  @prompt ~w(id hold question impact folds? recommendation remote instance thread unread?)a

  defp prompt(assigns), do: Map.take(assigns, @prompt)

  attr :id, :string, required: true
  attr :hold, Hold, required: true
  attr :question, :string, required: true
  attr :impact, :string, required: true
  attr :folds?, :boolean, required: true
  attr :recommendation, :string, required: true
  attr :remote, :string, required: true
  attr :instance, :string, required: true
  attr :thread, :map, required: true
  attr :unread?, :boolean, required: true, doc: "its machine is away, so what it is about is too"

  # What the agent asked, the same while it waits and once it is settled.
  defp decision_prompt(assigns) do
    ~H"""
    <p id={@id <> "-asked"} class="flex items-start gap-1.5 text-meta text-graphite">
      <.icon name={Ontic.Icons.of(:time)} class="mt-0.5 size-3.5 shrink-0" />
      Asked {Stamp.at(@hold.inserted_at)}.
    </p>
    <.agent_words
      :if={@question}
      id={@id <> "-question"}
      text={About.words(@question, @hold)}
      from={@hold.instance}
    />
    <.about_tiles
      id={@id}
      hold={@hold}
      remote={@remote}
      instance={@instance}
      thread={@thread}
      down={@unread?}
    />
    <div :if={@impact}>
      <.agent_words
        id={@id <> "-impact"}
        text={About.words(@impact, @hold)}
        from={@hold.instance}
        class={["text-meta text-ink-2", @folds? && "max-desk:line-clamp-3"]}
      />
      <.button
        :if={@folds?}
        id={@id <> "-impact-more"}
        type="button"
        intent={:tertiary}
        size="xs"
        aria-expanded="false"
        aria-controls={@id <> "-impact"}
        phx-click={
          JS.toggle_class("max-desk:line-clamp-3", to: "##{@id}-impact")
          |> JS.toggle_attribute({"aria-expanded", "true", "false"})
          |> JS.toggle(to: "##{@id}-impact-more [data-word]", display: "inline")
        }
        class="-ml-2 desk:hidden"
      >
        <span data-word>More</span><span data-word class="hidden">Less</span>
      </.button>
    </div>
    <p
      :if={@recommendation}
      id={@id <> "-recommendation"}
      class="text-meta text-graphite wrap-anywhere"
    >
      Recommended choice · <.line_words text={@recommendation} from={@hold.instance} />
    </p>
    """
  end

  attr :id, :string, required: true
  attr :hold, Hold, required: true
  attr :options, :list, required: true
  attr :remote, :string, default: nil, doc: "a path of a linked machine is none here"

  # All they could pick, with what they chose marked. An answer in their own words stands last.
  defp settled_options(assigns) do
    %{hold: hold, options: options} = assigns
    choice = decided(hold)["choice"]
    marked = for opt <- options, do: Map.put(opt, :chosen?, opt.label == choice)

    own =
      if choice && !Enum.any?(marked, & &1.chosen?),
        do: [%{label: "Your own answer", summary: choice, chosen?: true}],
        else: []

    assigns =
      assign(assigns,
        options: marked ++ own,
        did: decided(hold)["did"],
        path: decided(hold)["path"]
      )

    ~H"""
    <ul :if={@options != []} id={@id} aria-label="Options" class="grid grid-cols-1 gap-2">
      <li
        :for={opt <- @options}
        data-chosen={opt.chosen?}
        class={[
          "flex min-w-0 items-start gap-2 text-meta",
          if(opt.chosen?, do: "text-ink", else: "text-graphite")
        ]}
      >
        <span aria-hidden="true" class="grid size-4 shrink-0 place-items-center">
          <.icon :if={opt.chosen?} name="hero-check-circle-mini" class="size-4 text-icon" />
          <span :if={!opt.chosen?} class="size-3 rounded-round border border-line-strong"></span>
        </span>
        <span class="min-w-0 flex-1">
          <span class="flex flex-wrap items-baseline gap-x-2">
            <strong class="font-semibold text-ink-2 wrap-anywhere">{opt.label}</strong>
            <span :if={opt.chosen? and opt.label != "Your own answer"} class="text-caption">
              Your choice
            </span>
          </span>
          <span :if={opt.summary} class="block whitespace-pre-line wrap-anywhere" phx-no-format><.line_words text={opt.summary} from={@hold.instance} /></span>
          <span :if={opt.chosen? and @did != nil} id={@id <> "-did"} class="block wrap-anywhere">
            {@did}
            <.link :if={@path && !@remote} navigate={@path} class="underline underline-offset-2">
              Open
            </.link>
          </span>
        </span>
      </li>
    </ul>
    """
  end

  # What they decided, which the hold keeps once the answer went out. A linked machine on an
  # older Ontic says it in its result alone.
  defp decided(%Hold{status: :approved, payload: %{"decision" => %{} = decision}}), do: decision

  defp decided(%Hold{status: :approved, result: "Decided: " <> said} = hold) do
    said = said |> String.replace(~r/ \(\[\[f-\w+\]\]\)\.?\z/, "") |> String.trim_trailing(".")

    # Words of their own can begin as an option does: "Yes, but only on Friday".
    picked =
      Enum.find(decision_options(hold), fn %{label: label} ->
        label = String.trim_trailing(label, ".")
        said == label or String.starts_with?(said, label <> ". Note: ")
      end)

    if picked, do: %{"choice" => picked.label}, else: %{"choice" => said, "own" => true}
  end

  defp decided(_hold), do: %{}

  @doc """
  The choices of the pending decision `object/1` (`entry`) or
  `remote_object/1` (`row`) draws with `pinned`, for a sheet that keeps them
  in sight under the card. Dismiss stands apart, in the `:inner_block` row.
  """
  attr :entry, :map, default: nil
  attr :row, Row, default: nil
  attr :decision, :any, default: nil
  attr :down, :boolean, default: false
  attr :keeps, :boolean, default: false, doc: "an answer can wait here for its machine"
  attr :within, :string, default: ""
  attr :events_to, :any, default: nil
  slot :inner_block, doc: "what stands beside Dismiss"

  def pinned_choices(assigns) do
    assigns =
      if assigns.row,
        do:
          assign(remote_assigns(assigns),
            hold: assigns.row.data.hold,
            remote: assigns.row.id,
            thread: assigns.row.data[:thread]
          ),
        else:
          assign(assigns,
            thread: nil,
            hold: assigns.entry.hold,
            prefix: assigns.entry[:prefix] || "",
            off?: false,
            away?: false,
            remote: nil,
            note: nil
          )

    ~H"""
    <.decision_choices
      id={@prefix <> "decision-ask-" <> @hold.ref}
      hold={@hold}
      thread={@thread}
      options={decision_options(@hold)}
      down={@off?}
      away={@away?}
      remote={@remote}
      note={@note}
      events_to={@events_to}
      pinned
    >
      {render_slot(@inner_block)}
    </.decision_choices>
    """
  end

  attr :id, :string, required: true
  attr :hold, Hold, required: true
  attr :options, :list, required: true
  attr :down, :boolean, required: true
  attr :remote, :string, required: true
  attr :note, :string, required: true
  attr :events_to, :any, required: true
  attr :thread, :map, default: nil
  attr :pinned, :boolean, default: false
  attr :away, :boolean, default: false, doc: "an answer waits here for its machine"
  slot :inner_block

  defp decision_choices(assigns) do
    assigns =
      assign(assigns, tap: if(assigns.remote, do: "att_decide", else: "answer_decision_ask"))

    ~H"""
    <.remote_note id={@id <> "-note"} note={@note} />
    <.own_words
      id={@id}
      hold={@hold}
      remote={@remote}
      thread={@thread}
    />
    <div
      id={@id <> "-controls"}
      class={
        if @pinned,
          do: "flex flex-wrap gap-2",
          else: "grid grid-cols-1 gap-2 desk:flex desk:flex-wrap desk:items-center desk:justify-end"
      }
    >
      <.dismiss_decision
        :if={!@pinned}
        {dismiss(assigns)}
        class="max-desk:order-last max-desk:w-full desk:mr-auto"
      />
      <.button
        id={@id <> "-send"}
        type="button"
        phx-click={@tap}
        phx-target={@events_to}
        phx-value-id={@hold.id}
        phx-value-row={@remote}
        phx-value-choice=""
        disabled={@down}
        data-send-words
        class={if @pinned, do: "max-w-full grow whitespace-normal", else: "max-desk:w-full"}
      >
        Send as my answer
      </.button>
      <.button
        :for={{opt, idx} <- Enum.with_index(@options)}
        id={"#{@id}-opt-#{idx}"}
        type="button"
        intent={ThreadTrustComponents.option_intent(@options, recommendation(@hold), opt.label)}
        phx-click={@tap}
        phx-target={@events_to}
        phx-value-id={@hold.id}
        phx-value-row={@remote}
        phx-value-choice={opt.label}
        disabled={
          @down or ThreadTrustComponents.option_off?(opt) or
            (@away and KeptAnswers.acts?(@hold, opt.label))
        }
        class={
          if @pinned,
            do: "max-w-full grow whitespace-normal",
            else: "py-1.5 max-desk:w-full"
        }
      >
        {opt.label}
      </.button>
      <%!-- In the thread itself the card has no name of it. --%>
      <.button
        :if={!@pinned and @remote != nil and @thread[:name] != nil}
        id={@id <> "-open"}
        navigate={@thread.path}
        intent={:tertiary}
        class="max-desk:w-full"
      >
        Open thread
      </.button>
    </div>
    <div
      :if={@pinned}
      class="flex flex-wrap items-center justify-between gap-x-1 in-data-keyboard-open:hidden"
    >
      <.dismiss_decision {dismiss(assigns)} size="sm" class="-ml-2" />
      {render_slot(@inner_block)}
    </div>
    """
  end

  defp dismiss(assigns) do
    assigns
    |> Map.take([:id, :hold, :remote, :events_to])
    |> Map.put(:down, assigns.down or assigns.away)
  end

  attr :id, :string, required: true
  attr :hold, Hold, required: true
  attr :down, :boolean, required: true
  attr :remote, :string, required: true
  attr :events_to, :any, required: true
  attr :size, :string, default: "md"
  attr :class, :string, required: true

  defp dismiss_decision(assigns) do
    ~H"""
    <.button
      id={@id <> "-dismiss"}
      type="button"
      size={@size}
      intent={:tertiary}
      phx-target={@events_to}
      {click(@remote, "dismiss", %{"phx-click" => "deny_hold", "phx-value-id" => @hold.id})}
      disabled={@down}
      class={@class}
    >
      Dismiss
    </.button>
    """
  end

  @doc """
  What the owner's words add to `decision` on a peer's `row`: the note, and for a question
  dismissed with one the answers an older machine takes instead. `:slug` is the thread that gets
  the note as a message where an older machine would drop it.
  """
  @spec own_words_opts(Row.t(), map()) :: keyword()
  def own_words_opts(%Row{kind: kind, data: data}, params) do
    case {Words.clean(params["note"]), kind} do
      {nil, _kind} -> []
      {note, :question} -> [note: note, own_answers: question_answers(data.hold, %{}, note)]
      {note, _kind} -> [note: note, slug: get_in(data, [:thread, :slug])]
    end ++ shown_draft(kind, params)
  end

  # The version of the text on this screen, which that machine compares with its own.
  defp shown_draft(:draft, %{"revision" => _} = params),
    do: params |> Home.approval() |> Keyword.take([:revision, :as_is])

  defp shown_draft(_kind, _params), do: []

  @doc "What the owner chose, in words."
  @spec chose(map()) :: String.t()
  def chose(%{"own" => true, "choice" => words}), do: "You answered: #{short(words)}"

  def chose(%{"choice" => choice} = answer) do
    with_note = if answer["note"] in [nil, ""], do: "", else: ", with your note"
    "You chose #{String.trim_trailing(choice, ".")}#{with_note}."
  end

  defp short(words),
    do: if(String.length(words) > 140, do: String.slice(words, 0, 139) <> "…", else: words)

  defp recommendation(%Hold{payload: payload}) do
    payload = payload || %{}
    non_empty_text(payload["recommendation"] || payload[:recommendation])
  end

  @doc """
  What the owner chose and Undo, while the answer to a decision can still be taken back
  (ontic.attention.decision_undo). `undo` names it to the Shell: `id` of a hold here
  or `row` of one on a linked machine.
  """
  attr :id, :string, required: true
  attr :answer, :map, required: true
  attr :undo, :map, required: true

  attr :doing, :string,
    default: nil,
    doc: "what Ontic does on this answer now, which cannot be taken back"

  def answer_kept(assigns) do
    ~H"""
    <div
      id={@id}
      role="status"
      data-answer-kept
      class="flex items-center gap-2 text-body font-semibold text-ink"
    >
      <.spinner :if={@doing} />
      <.icon
        :if={!@doing}
        name={if @answer["for"], do: Ontic.Icons.of(:queued, :mini), else: "hero-check-circle-mini"}
        class="size-4.5 shrink-0 text-icon"
      />
      <span class="min-w-0 flex-1 wrap-anywhere">
        {@doing || chose(@answer) <> goes_out(@answer)}
      </span>
      <.button
        :if={!@doing and @answer["tried"] != true}
        id={@id <> "-undo"}
        type="button"
        intent={:recovery}
        phx-click="shell_undo_decision"
        phx-value-id={@undo[:id]}
        phx-value-row={@undo[:row]}
      >
        {undo_word(@answer)}
      </.button>
    </div>
    """
  end

  @doc "What a card says of the answer it was given: what they chose, or what Ontic does on it now."
  @spec kept_words(Hold.t()) :: String.t()
  def kept_words(%Hold{answer: answer} = hold),
    do: doing(hold, decision_options(hold)) || chose(answer) <> goes_out(answer)

  @doc "What a page says once it kept `answer` for its machine (ontic.attention.kept_answers)."
  @spec waits_words(map()) :: String.t()
  def waits_words(answer), do: chose(answer) <> goes_out(answer)

  # An answer that waits for its machine says so.
  defp goes_out(%{"for" => name, "tried" => true}),
    do: " It may have arrived. Ontic looks when #{name} is back."

  defp goes_out(%{"for" => name}), do: " It goes out when #{name} is back."
  defp goes_out(_answer), do: ""

  @doc "The button that takes `answer` back: for a few seconds, or as long as it waits."
  @spec undo_word(map()) :: String.t()
  def undo_word(%{"for" => _name}), do: "Take back"
  def undo_word(_answer), do: "Undo"

  defp doing(%Hold{answer: %{"acts" => true, "choice" => choice}}, options) do
    Enum.find_value(options, &(&1.label == choice && &1.act && &1.act.doing <> "."))
  end

  defp doing(_hold, _options), do: nil

  defp decision_options(%Hold{payload: payload, instance: from}) do
    payload = payload || %{}

    ThreadTrustComponents.normalize_decision_options(
      payload["options"] || payload[:options] || [],
      from
    )
  end

  @doc """
  Inline thread object for a durable `:routine_proposal` hold (`routines.propose`):
  renders the routine name, cadence and target agent, reason, the exact prompt, `Dismiss` (`deny_hold`), and `Approve routine` (`approve_hold`), or
  its settled receipt once decided. A command draws `command_approval/1` in place
  of the preview.
  """
  attr :hold, Hold, required: true
  attr :who, :string, required: true
  attr :pick, :map, default: nil
  attr :fold, :string, default: nil
  attr :prefix, :string, default: ""
  attr :down, :boolean, default: false, doc: "its machine is out of reach, so its buttons are off"
  attr :remote, :string, default: nil, doc: "the row id of a peer's hold, whose answer goes there"
  attr :instance, :string, default: nil, doc: "the machine it waits on, tagged in its tray"
  attr :thread, :map, default: nil, doc: "the thread it came from, by name and path"
  attr :project, :string, default: nil, doc: "the project it belongs to, attributed in its tray"
  attr :note, :string, default: nil, doc: "why its buttons are off, on a peer's hold"
  attr :events_to, :any, default: nil, doc: "the component its taps go to, the page by default"

  attr :snooze, :any,
    default: true,
    doc: "what names a peer's hold to the snooze menu, nil for none"

  attr :chat, :map, default: nil, doc: "what card_chat/1 asks about"

  def routine_proposal_object(assigns) do
    %{hold: hold} = assigns
    payload = hold.payload || %{}
    cron = non_empty_text(payload["cron"] || payload[:cron])

    cadence =
      if cron do
        OnticWeb.Components.ScheduleComponents.schedule_phrase(cron)
      else
        non_empty_text(payload["cadence"] || payload[:cadence])
      end

    name =
      non_empty_text(payload["name"] || payload[:name]) ||
        non_empty_text(hold.target) ||
        hold.ref ||
        "Proposed routine"

    assigns =
      assign(assigns,
        pending?: hold.status == :pending,
        asks?: Hold.asking?(hold),
        command?: payload["runs"] == "command",
        id: assigns.prefix <> "routine-proposal-" <> hold.ref,
        name: name,
        cadence: cadence,
        agent_name: non_empty_text(payload["agent_name"] || payload[:agent_name]),
        reason: non_empty_text(payload["reason"] || payload[:reason]),
        prompt: non_empty_text(payload["prompt"] || payload[:prompt])
      )

    ~H"""
    <section
      id={@id}
      data-status={hold_status(@hold)}
      data-folded={Hold.snoozed?(@hold) and folds?(@id)}
      data-pill={"Approve " <> @name}
      class={[
        "max-w-(--o-layout-object) overflow-hidden rounded-obj border bg-raised data-folded:*:border-b-0 data-folded:*:not-first:hidden",
        if(@asks?, do: "border-line-strong shadow-raise", else: "border-line")
      ]}
    >
      <.tray
        id={@id <> "-tray"}
        pick={@pick}
        fold={@fold}
        toggle={@id <> "-toggle"}
        card={@id}
        hold={@hold}
        snooze={@snooze}
        whole
      >
        <span class="wrap-anywhere">{@name}</span> <.ref_after ref={hold_ref(@hold, @instance)} />
        <:lamp>
          <.project_tag :if={@project} id={@id <> "-project"} name={@project} />
          <.peer_place :if={@instance} id={@id} instance={@instance} thread={@thread} />
          <.lamp :if={@asks?} kind="turn" id={@id <> "-lamp"}>Routine</.lamp>
          <.lamp :if={!@asks?} kind={settled_lamp(@hold)}>{settled_word(@hold)}</.lamp>
        </:lamp>
      </.tray>
      <div :if={@pending? && @command?} class="grid grid-cols-1 gap-3 px-4 py-3.5">
        <.command_approval
          chat={@chat}
          id={@id <> "-command"}
          hold={@hold}
          who={@who}
          row={@remote}
          remote={@remote}
          thread={@thread}
          path={if @remote && @thread[:name], do: @thread.path}
          down={@down}
          events_to={@events_to}
        />
        <.remote_note id={@id <> "-note"} note={@note} />
      </div>
      <div :if={@pending? && !@command?} class="grid grid-cols-1 gap-3 px-4 py-3.5">
        <p id={@id <> "-asked"} class="flex items-start gap-1.5 text-meta text-graphite">
          <.icon name={Ontic.Icons.of(:time)} class="mt-0.5 size-3.5 shrink-0" />
          {@who} proposed this routine {Stamp.at(@hold.inserted_at)}.
        </p>
        <p :if={@cadence || @agent_name} id={@id <> "-cadence"} class="text-meta text-ink-2">
          {@cadence}<span :if={@cadence && @agent_name}> · </span>{@agent_name}
        </p>
        <.agent_words :if={@reason} id={@id <> "-reason"} text={@reason} from={@hold.instance} />
        <.routine_words :if={@prompt} id={@id <> "-prompt"} text={@prompt} />
        <.card_chat id={@id} chat={@chat} class="-mx-4" />
        <div data-card-foot data-own-words class="grid min-w-0 gap-3">
          <.remote_note id={@id <> "-note"} note={@note} />
          <.own_words id={@id} hold={@hold} remote={@remote} thread={@thread} note_only? />
          <div
            id={@id <> "-controls"}
            class="grid grid-cols-1 gap-2 desk:flex desk:flex-wrap desk:justify-end"
          >
            <.button
              id={@id <> "-dismiss"}
              type="button"
              intent={:tertiary}
              phx-target={@events_to}
              {click(@remote, "deny", %{"phx-click" => "deny_hold", "phx-value-id" => @hold.id})}
              disabled={@down}
              class="max-desk:order-last max-desk:w-full desk:mr-auto desk:-ml-3.5"
            >
              Dismiss
            </.button>
            <.button
              id={@id <> "-approve"}
              type="button"
              intent={:secondary}
              phx-target={@events_to}
              {click(@remote, "approve", %{"phx-click" => "approve_hold", "phx-value-id" => @hold.id})}
              disabled={@down}
              class="max-desk:w-full"
            >
              Approve routine
            </.button>
            <%!-- In the thread itself the card has no name of it. --%>
            <.button
              :if={@remote != nil and @thread[:name] != nil}
              id={@id <> "-open"}
              navigate={@thread.path}
              intent={:tertiary}
              class="max-desk:w-full"
            >
              Open thread
            </.button>
          </div>
        </div>
      </div>
      <.receipt :if={!@pending?} id={@id <> "-receipt"} hold={@hold} />
    </section>
    """
  end

  attr :id, :string, required: true
  attr :text, :string, required: true

  # What each run sends the agent, word for word.
  defp routine_words(assigns) do
    ~H"""
    <div class="grid min-w-0 gap-1 rounded-md bg-well px-3 py-2">
      <span class="text-caption font-semibold text-graphite">Instructions</span>
      <.exact_words
        id={@id}
        text={@text}
        lines={6}
        characters={500}
        class="text-body-sm text-ink-2"
      />
    </div>
    """
  end

  @doc """
  The approval of a command an agent proposes (ontic.command_routines.req.approval):
  all of what it runs, then Dismiss, Approve and Approve and run now. The thread, its
  Ledger, Review and Home each put it under a head of their own with the routine's
  name. On Home `row` names the Waiting on you row its taps go to.
  """
  attr :id, :string, required: true
  attr :hold, Hold, required: true
  attr :who, :string, default: "The agent", doc: "who proposed it, by name"
  attr :size, :string, default: "sm"
  attr :row, :string, default: nil
  attr :path, :string, default: nil, doc: "the thread it was proposed in"
  attr :remote, :string, default: nil, doc: "the row id of a peer's hold"
  attr :thread, :map, default: nil, doc: "the thread of a peer's hold"
  attr :down, :boolean, default: false
  attr :events_to, :any, default: nil, doc: "the component its taps go to, the page by default"

  attr :chat, :map, default: nil, doc: "what card_chat/1 asks about"

  def command_approval(assigns) do
    {approve, deny, target} =
      if assigns.row,
        do: {"att_approve", "att_deny", [{"phx-value-row", assigns.row}]},
        else: {"approve_hold", "deny_hold", [{"phx-value-id", assigns.hold.id}]}

    assigns = assign(assigns, approve: approve, deny: deny, target: target)

    ~H"""
    <CommandComponents.command_proposal
      id={@id}
      payload={@hold.payload}
      from={@hold.instance}
      who={@who}
      at={@hold.inserted_at}
    >
      <:actions>
        <.card_chat id={@id} chat={@chat} class="-mx-4 w-auto grow basis-full" />
        <div data-card-foot data-own-words class="grid w-full gap-3">
          <.own_words id={@id} hold={@hold} remote={@remote} thread={@thread} note_only? />
          <div class="flex w-full flex-wrap items-center justify-end gap-2">
            <.button
              id={@id <> "-dismiss"}
              type="button"
              size={@size}
              intent={:tertiary}
              phx-click={@deny}
              phx-target={@events_to}
              disabled={@down}
              class="max-desk:order-last max-desk:w-full desk:mr-auto desk:-ml-2.5"
              {@target}
            >
              Dismiss
            </.button>
            <.button
              id={@id <> "-approve"}
              type="button"
              size={@size}
              intent={:secondary}
              phx-click={@approve}
              phx-target={@events_to}
              disabled={@down}
              class={grow()}
              {@target}
            >
              Approve
            </.button>
            <.button
              id={@id <> "-run"}
              type="button"
              size={@size}
              intent={:tertiary}
              phx-click={@approve}
              phx-target={@events_to}
              phx-value-run="now"
              disabled={@down}
              class={grow()}
              {@target}
            >
              Approve and run now
            </.button>
            <.button
              :if={@path}
              id={@id <> "-open"}
              size={@size}
              intent={:tertiary}
              navigate={@path}
              class={grow()}
            >
              Open thread
            </.button>
          </div>
        </div>
      </:actions>
    </CommandComponents.command_proposal>
    """
  end

  @doc "`Ontic.Holds.approve/3`'s options for a tap on Approve or Approve and run now, with a note."
  @spec approval_opts(map()) :: keyword()
  def approval_opts(params) do
    note = Words.clean(params["note"])

    if(params["run"] == "now", do: [run_now: true], else: []) ++
      if(note, do: [note: note], else: [])
  end

  @doc "The same for a peer's `row` (`own_words_opts/2`)."
  @spec peer_approval_opts(Row.t(), map()) :: keyword()
  def peer_approval_opts(row, params),
    do: params |> approval_opts() |> Keyword.merge(own_words_opts(row, params))

  @doc "What the page says after that tap."
  @spec approval_done(map()) :: String.t()
  def approval_done(%{"run" => "now"}), do: "Approved. It starts now."
  def approval_done(_params), do: "Approved."

  @doc "Why an approval did not go through, in words. A field that is wrong gives its first error."
  @spec approval_failed(term()) :: String.t()
  def approval_failed(%Ecto.Changeset{errors: [_ | _] = errors}) do
    {field, {message, opts}} = List.last(errors)

    message =
      Regex.replace(~r/%{(\w+)}/, message, fn _all, key ->
        opts |> Enum.find_value("", fn {k, v} -> to_string(k) == key && v end) |> to_string()
      end)

    # Ecto's own messages leave the field out: "can't be blank".
    if message =~ ~r/\A[a-z]/,
      do: "Could not approve. #{Phoenix.Naming.humanize(field)} #{full_stop(message)}",
      else: "Could not approve. #{full_stop(message)}"
  end

  def approval_failed({:refused, text}) when is_binary(text), do: "Could not approve. #{text}"
  def approval_failed(_reason), do: "Could not approve. Try again."

  defp full_stop(text), do: String.trim_trailing(text, ".") <> "."

  defp non_empty_text(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp non_empty_text(_), do: nil

  ## Turn ends

  @doc """
  A turn that ended early: the tray "Turn ended" with no lamp, since the
  thread's header already says Stuck, what happened and when, one sentence on what the next message does, and,
  for a restart that stopped it, a crash, a quota or an expired login, "Run it again on" with the profiles that
  can run it, a fold of the ones that can't with their
  reasons, and Retry on the picked profile. A restart that Recovery
  resumed by id is a quiet line, not this object.
  """
  attr :ended, :map, required: true

  def ended_object(assigns) do
    assigns = assign(assigns, :picked, picked(assigns.ended))

    ~H"""
    <section
      id={@ended.id}
      data-reason={@ended.reason}
      class="max-w-(--o-layout-object) overflow-hidden rounded-obj border border-line bg-shelf"
    >
      <header class="flex items-center gap-2 border-b border-line px-4 py-2.5">
        <.icon name="hero-exclamation-triangle-micro" class="size-4 text-icon" />
        <b class="min-w-0 flex-1 text-body font-semibold">Turn ended</b>
      </header>
      <div class="grid grid-cols-1 gap-2.5 px-4 py-3.5">
        <p id={@ended.id <> "-title"} class="text-body font-semibold text-ink">{@ended.title}</p>
        <p :if={@ended.detail} class="text-body-sm text-ink-2">{@ended.detail}</p>
        <p id={@ended.id <> "-next"} class="text-body-sm text-ink-2">{@ended.next}</p>
        <%= if @ended.retryable? do %>
          <%= case @ended.retry do %>
            <% nil -> %>
              <p class="flex items-center gap-2 text-meta text-graphite">
                <.spinner /> Checking which profiles have headroom
              </p>
            <% retry -> %>
              <.retry_list
                :if={not match?(%{allowed: [_], refused: []}, retry)}
                id={@ended.id}
                retry={retry}
                pick={@ended.pick}
              />
          <% end %>
        <% end %>
        <div
          :if={@picked || @ended[:diagnose]}
          id={@ended.id <> "-actions"}
          class="flex flex-wrap items-center justify-end gap-2"
        >
          <.button
            :if={@picked}
            id={@ended.id <> "-retry"}
            type="button"
            size="sm"
            phx-click="retry"
            phx-value-pair={key(@picked)}
            class="max-desk:flex-1"
          >
            <.icon name="hero-arrow-path-mini" class="size-4" /> Retry on {@picked.label}
          </.button>
          <.diagnose
            :if={@ended[:diagnose]}
            id={@ended.id <> "-diagnose"}
            failure={@ended.diagnose}
            class="max-desk:flex-1"
          />
        </div>
      </div>
    </section>
    """
  end

  # The profile Retry runs on: the one picked among the allowed.
  defp picked(%{retryable?: true, retry: %{allowed: allowed}, pick: pick}),
    do: Enum.find(allowed, &(key(&1) == pick))

  defp picked(_ended), do: nil

  attr :id, :string, required: true
  attr :retry, :map, required: true
  attr :pick, :string, default: nil

  defp retry_list(assigns) do
    ~H"""
    <div class="grid gap-2">
      <p class="text-caption font-semibold tracking-snug text-graphite">Run it again on</p>
      <p :if={@retry.allowed == []} class="text-meta text-graphite">
        No other profile can run this agent.
      </p>
      <form
        :if={@retry.allowed != []}
        id={@id <> "-retry-form"}
        phx-change="retry_pick"
        class="grid gap-1.5"
      >
        <label
          :for={p <- @retry.allowed}
          id={@id <> "-retry-" <> key(p)}
          class={[
            "flex min-h-(--o-hit) cursor-pointer items-center gap-3 rounded-md border bg-raised px-3 py-2 transition-colors duration-(--o-dur-fast)",
            if(key(p) == @pick, do: "border-ink", else: "border-line hover:bg-hover")
          ]}
        >
          <input
            type="radio"
            name="pair"
            value={key(p)}
            checked={key(p) == @pick}
            class="size-4 accent-ink"
          />
          <.profile_choice profile={p} />
        </label>
      </form>
      <details :if={@retry.refused != []} id={@id <> "-refused"} class="group/fold" open>
        <summary class="flex min-h-(--o-control-sm) cursor-pointer list-none items-center gap-1.5 text-meta font-semibold text-ink-2 [&::-webkit-details-marker]:hidden">
          <.icon
            name="hero-chevron-right-micro"
            class="size-3.5 transition-transform group-open/fold:rotate-90"
          />
          {length(@retry.refused)} {if length(@retry.refused) == 1,
            do: "profile can't",
            else: "profiles can't"} run this agent
        </summary>
        <.refusals id={@id} refused={@retry.refused} />
      </details>
    </div>
    """
  end

  @doc """
  A retry card's words: the harness by its mark and the profile tinted by
  its domain, then how much of its quota is left, as Home's Retry says it.
  The thread's and the worker's retry pickers share it.
  """
  attr :profile, :map, required: true, doc: "a retry pair: harness, profile, domain, headroom"

  def profile_choice(assigns) do
    ~H"""
    <span class="grid min-w-0 gap-0.5">
      <span class="flex min-w-0 flex-wrap items-center gap-1.5 text-body-sm" phx-no-format><.harness_name harness={@profile.harness} /> <.profile_tag profile={@profile.profile} domain={@profile.domain} /></span>
      <span class="text-meta text-graphite">{left(@profile.headroom)}</span>
    </span>
    """
  end

  @doc """
  The profiles a retry can't use, grouped by why, so each reason reads once
  after the profiles it covers. Each profile carries `<id>-out-<harness>:<profile>`.
  """
  attr :id, :string, required: true
  attr :refused, :list, required: true

  def refusals(assigns) do
    ~H"""
    <ul class="mt-1 grid gap-2 pl-5 text-meta">
      <li
        :for={{{reason, profiles}, i} <- Enum.with_index(by_reason(@refused))}
        id={@id <> "-why-#{i}"}
        class="grid gap-1 text-graphite"
      >
        <span class="flex flex-wrap items-center gap-x-3 gap-y-1">
          <span
            :for={p <- profiles}
            id={@id <> "-out-" <> key(p)}
            class="inline-flex items-center gap-1.5"
            phx-no-format
          ><.harness_name harness={p.harness} /> <.profile_tag profile={p.profile} domain={p.domain} /></span>
        </span>
        <span>{reason}</span>
      </li>
    </ul>
    """
  end

  defp by_reason(profiles) do
    for reason <- profiles |> Enum.map(& &1.reason) |> Enum.uniq(),
        do: {reason, Enum.filter(profiles, &(&1.reason == reason))}
  end

  defp key(p), do: "#{p.harness}:#{p.profile}"

  defp left(nil), do: "Usage unknown"
  defp left(n), do: "#{round(n)}% left"

  ## Sign-off objects

  @doc """
  The sign-off object of a draft hold, on home and in the drafting agent's
  thread (ontic.attention.signoff_lists_facts): the draft as mcpd will send
  it, every fact it cites with its review state, D1's notices above Approve
  (a possible secret, an unscreened draft), "If you approve" and "If you
  deny", the line on where the hold stands (ontic.attention.hold_state_lines),
  and Deny and "Approve and confirm N facts", or "Approve" with nothing to
  confirm. Each is one tap, whatever risk mcpd gives the card.

  `view` is `Ontic.Attention.signoff/3`'s map.
  """
  attr :id, :string, required: true
  attr :view, :map, required: true
  attr :who, :string, required: true
  attr :pick, :map, default: nil
  attr :fold, :string, default: nil, doc: "on Home, the index row its title folds it back into"

  attr :snooze, :any,
    default: true,
    doc: "what names a peer's hold to the snooze menu, nil for none"

  attr :disabled, :boolean, default: false

  attr :no_approve, :boolean, default: false, doc: "only Approve is off: that machine's mcpd is"
  attr :preparing, :boolean, default: false
  attr :preparation_failure, :map, default: nil

  attr :remote, :string,
    default: nil,
    doc: "the Waiting on you row id of a peer's draft, whose decisions go to that peer"

  attr :instance, :string, default: nil, doc: "the machine it waits on, tagged in its tray"
  attr :there, :any, default: nil, doc: "a peer's draft: the machine and its row there"
  attr :thread, :map, default: nil, doc: "the thread it came from, by name and path"
  attr :project, :string, default: nil, doc: "the project it belongs to, attributed in its tray"
  attr :note, :string, default: nil, doc: "why its buttons are off, on a peer's draft"
  attr :events_to, :any, default: nil, doc: "the component its taps go to, the page by default"

  attr :chat, :map, default: nil, doc: "what card_chat/1 asks about"

  def signoff_object(assigns) do
    %{view: view} = assigns

    assigns =
      assign(assigns,
        hold: view.hold,
        row: assigns.remote || Row.dom_id(["hold", view.hold.ref]),
        recipient: Draft.recipient(view.hold, view[:card]),
        sent_fields: Draft.sent_fields(view.hold)
      )
      |> assign_failure()
      |> assign_send()

    ~H"""
    <section
      id={@id}
      tabindex="-1"
      data-kind="signoff"
      aria-busy={@preparing}
      data-status={hold_status(@hold)}
      data-folded={Hold.snoozed?(@hold) and folds?(@id)}
      data-pill={"Review the " <> draft_pill(@hold, :lower)}
      class={[
        "o-signoff",
        frame_class(),
        if(Hold.asking?(@hold), do: "border-line-strong shadow-raise", else: "border-line")
      ]}
    >
      <.tray
        id={@id <> "-tray"}
        pick={@pick}
        fold={@fold}
        toggle={@id <> "-toggle"}
        card={@id}
        hold={@view.hold}
        snooze={@snooze}
        whole
      >
        Sign off: {draft_pill(@hold)} <.ref_after ref={hold_ref(@hold, @instance)} />
        <:lamp>
          <.project_tag :if={@project} id={@id <> "-project"} name={@project} />
          <.peer_place :if={@instance} id={@id} instance={@instance} thread={@thread} />
          <.lamp :if={Hold.asking?(@hold)} kind="turn">Your call</.lamp>
          <.lamp :if={!Hold.asking?(@hold)} kind={settled_lamp(@hold)}>{draft_word(@hold)}</.lamp>
        </:lamp>
      </.tray>
      <div class="grid grid-cols-1 gap-3 px-4 py-3.5">
        <p class="text-body font-semibold text-ink wrap-anywhere">
          {@who} wrote this draft.
        </p>
        <p :if={@recipient} id={@id <> "-to"} class="text-meta text-graphite wrap-anywhere">
          Goes to
          <span class="font-medium text-ink">{@recipient}</span><span :if={@hold.payload["thread_ts"]}>, in thread {@hold.payload["thread_ts"]}</span>
        </p>
        <.live_component
          :if={@text?}
          module={DraftText}
          id={@id <> "-text"}
          card={@id}
          hold={@hold}
          there={@there}
          edits={@edits}
        />
        <p
          :if={!@text?}
          id={@id <> "-body"}
          class="rounded-md bg-well px-3 py-2.5 text-body-sm whitespace-pre-wrap text-ink wrap-anywhere"
          phx-no-format
        >{@hold.payload["body"]}</p>
        <dl
          :if={@sent_fields != []}
          id={@id <> "-fields"}
          class="grid grid-cols-1 gap-1.5 text-meta"
        >
          <div
            :for={{name, value} <- @sent_fields}
            class="flex min-w-0 flex-col gap-0.5 desk:flex-row desk:gap-3"
          >
            <dt class="shrink-0 font-semibold text-ink wrap-anywhere desk:w-28">{name}</dt>
            <dd class="min-w-0 whitespace-pre-wrap text-ink-2 wrap-anywhere">{value}</dd>
          </div>
        </dl>
        <div :if={@view.facts != []} id={@id <> "-facts"} class="grid gap-1.5">
          <p class="text-caption font-semibold tracking-snug text-graphite">It cites</p>
          <ul class="grid gap-1">
            <.fact_line :for={f <- @view.facts} id={@id <> "-fact-" <> f.ref} fact={f} />
          </ul>
        </div>
        <p
          :for={{notice, i} <- Enum.with_index(@notices)}
          id={@id <> "-notice-#{i}"}
          class="flex items-start gap-1.5 rounded-md bg-stuck-wash px-3 py-2 text-meta font-medium text-stuck-ink"
        >
          <.icon name="hero-shield-exclamation-micro" class="mt-0.5 size-3.5 shrink-0" />
          <span class="min-w-0 flex-1 wrap-anywhere">{notice}</span>
        </p>
        <div :if={@failure} class="rounded-md bg-stuck-wash px-3 py-2">
          <.failure id={@id <> "-failure"} failure={@failure}>{@failure_text}</.failure>
        </div>
        <.failure
          :if={@preparation_failure}
          id={@id <> "-review-failure"}
          failure={@preparation_failure}
        >
          Could not show the draft's review details.
        </.failure>
        <.consequences :if={@view.pending?} approve={@view.if_approve} deny={@view.if_deny} />
        <p
          :if={@view.line}
          id={@id <> "-line"}
          class="flex items-start gap-1.5 text-meta text-graphite"
        >
          <.icon name={Ontic.Icons.of(:time)} class="mt-0.5 size-3.5 shrink-0" /> {@view.line}
        </p>
        <.remote_note :if={!@view.pending?} id={@id <> "-note"} note={@note} />
        <.card_chat :if={@view.pending?} id={@id} chat={@chat} class="-mx-4" />
        <div
          :if={@view.pending?}
          data-card-foot
          data-own-words
          class="o-signoff-rest grid min-w-0 gap-3"
        >
          <.remote_note id={@id <> "-note"} note={@note} />
          <.own_words
            id={@id}
            hold={@hold}
            remote={@remote}
            thread={@thread}
            note_only?
            placeholder={ask_words(@chat)}
          />
          <.ask_buttons :if={@chat} id={@id} chat={@chat} />
          <div
            id={@id <> "-left-words"}
            data-with-words
            class="flex flex-wrap items-center justify-between gap-2 rounded-md bg-turn-wash px-3 py-2 text-meta text-turn-ink"
          >
            <p class="min-w-0 wrap-anywhere">Your words are not in the draft.</p>
            <.button
              id={@id <> "-as-is"}
              type="button"
              intent={:tertiary}
              size="xs"
              phx-target={@approve_to}
              {@tap}
              phx-value-as_is="true"
              disabled={@no_send?}
            >
              Send unchanged and pass this on
            </.button>
          </div>
          <div
            id={@id <> "-controls"}
            class={[controls_class(1), "-mx-4 border-t border-line px-4 pt-3"]}
          >
            <.button
              id={@id <> "-deny"}
              type="button"
              safe
              phx-target={@events_to}
              {click(@remote, "deny", %{
                "phx-click" => "att_deny",
                "phx-value-row" => @row,
                "phx-value-hold" => @hold.ref
              })}
              disabled={@disabled}
              class={grow()}
            >
              <span data-no-words>Deny</span><span data-with-words>Deny with these words</span>
            </.button>
            <.button
              id={@id <> "-approve-off"}
              type="button"
              intent={:irreversible}
              disabled
              data-with-words
              class={grow()}
            >
              {@view.approve}
            </.button>
            <.live_component
              :if={@sends?}
              module={DraftSend}
              id={@id <> "-send"}
              button={@id <> "-approve"}
              hold={@hold}
              digest={(@view[:card] || %{})["digest"]}
              label={@view.approve}
              disabled={@no_send?}
              class={grow()}
            />
            <.button
              :if={!@sends?}
              id={@id <> "-approve"}
              type="button"
              intent={:irreversible}
              phx-target={@events_to}
              {@tap}
              disabled={@no_send?}
              data-no-words
              class={grow()}
            >
              {@view.approve}
            </.button>
          </div>
        </div>
      </div>
      <.receipt
        :if={!@view.pending? and !(@failure && @hold.status == :failed)}
        id={@id <> "-receipt"}
        hold={@hold}
      />
    </section>
    """
  end

  defp ask_words(%{draft: %{changes?: true}}), do: "Ask about this, or say what to change"
  defp ask_words(%{}), do: "Ask about this, or add a note"
  defp ask_words(nil), do: nil

  # Where Approve goes. A draft whose text changed waits for its card in mcpd, off the page's
  # process, on the machine that has it.
  defp assign_send(%{hold: hold, remote: remote} = assigns) do
    pending? = assigns.view.pending?
    sends? = remote == nil and pending? and hold.revision > 0
    # While its machine is away nothing there can change.
    edits = if remote, do: assigns.view[:edits?] == true and not assigns.disabled

    tap =
      click(remote, "approve", %{
        "phx-click" => "att_signoff",
        "phx-value-row" => assigns.row,
        "phx-value-hold" => hold.ref,
        "phx-value-digest" => (assigns.view[:card] || %{})["digest"]
      })

    assign(assigns,
      text?: pending? and DraftText.shows?(hold, edits),
      edits: edits,
      sends?: sends?,
      approve_to: if(sends?, do: "#" <> assigns.id <> "-send", else: assigns.events_to),
      tap: Map.put(tap, "phx-value-revision", hold.revision),
      no_send?:
        assigns.disabled or assigns.no_approve or assigns.preparing or
          assigns.preparation_failure != nil
    )
  end

  # A sign-off that failed draws its message through failure/1, with its
  # Diagnose: the card error in place of its notice, or a failed write's
  # result and time in place of the receipt.
  defp assign_failure(%{hold: hold, view: view} = assigns) do
    case hold_failure(hold) do
      nil ->
        assign(assigns, failure: nil, failure_text: nil, notices: view.notices)

      %{error: error} = failure ->
        text = if hold.status == :failed, do: receipt_text(hold), else: error
        assign(assigns, failure: failure, failure_text: text, notices: view.notices -- [error])
    end
  end

  # A draft whose mcpd card did not open, or whose approved write failed:
  # what its Diagnose sends. Any other hold has no failure.
  defp hold_failure(%Hold{kind: :draft, status: :failed} = hold),
    do: hold_failure(hold, "Sending draft #{hold.ref} through mcpd", hold.result)

  defp hold_failure(%Hold{kind: :draft, payload: %{"card_error" => error}} = hold)
       when is_binary(error),
       do:
         hold_failure(
           hold,
           "Opening the sign-off card for draft #{hold.ref} in mcpd",
           "mcpd could not open the sign-off card: " <> error
         )

  defp hold_failure(_hold), do: nil

  defp hold_failure(hold, what, error) do
    %{
      what: what,
      error: error || "no error recorded",
      at: hold.updated_at,
      records: [{"hold", hold.ref}, {"session", hold.session_id}, {"target", hold.target}],
      modules: ["Ontic.Holds.Draft", "Ontic.Holds.Sender", "Ontic.Mcpd.Client"]
    }
  end

  # "Slack message to Sam"; :lower keeps a plain "message" lower
  # case inside a sentence.
  defp draft_pill(hold, case \\ :upper)

  defp draft_pill(%Hold{payload: %{"kind" => kind}} = hold, _case) when is_binary(kind),
    do: "#{kind |> String.replace("_", " ") |> String.capitalize()} to #{Draft.target(hold)}"

  defp draft_pill(%Hold{target: target}, :lower), do: "message to #{target}"
  defp draft_pill(%Hold{target: target}, :upper), do: "Message to #{target}"

  defp draft_word(%Hold{status: :sent}), do: "Sent"
  defp draft_word(%Hold{status: :failed}), do: "Failed"
  defp draft_word(hold), do: settled_word(hold)

  @doc """
  A cited fact: its glyph and marks, its ref, the statement and its review
  state. A peer's draft cites facts that live there, which arrive as plain
  maps with their words already drawn (`Ontic.Fleet.Remote.rows/1`).
  """
  attr :id, :string, required: true
  attr :fact, :map, required: true

  def fact_line(assigns) do
    assigns = assign(assigns, fact_words(assigns.fact))

    ~H"""
    <li id={@id} data-review={@review} class="flex items-center gap-2 text-meta">
      <Glyphs.kind_glyph kind={:source} marks={@marks} class="size-3.5 shrink-0" />
      <span class="min-w-0 flex-1 text-ink-2 wrap-anywhere">
        <span class="font-mono text-code text-graphite">{@fact.ref}</span>
        {@statement}
      </span>
      <span class={[
        "shrink-0 text-caption font-semibold",
        if(@unreviewed?, do: "text-ink", else: "text-graphite")
      ]}>
        {@label}
      </span>
    </li>
    """
  end

  defp fact_words(%Fact{} = fact) do
    unreviewed? = Attention.unreviewed?(fact)

    %{
      unreviewed?: unreviewed?,
      review: if(unreviewed?, do: "unreviewed", else: fact.review),
      marks: FactComponents.marks(fact),
      statement: Attention.statement(fact),
      label: FactComponents.review_label(fact, nil)
    }
  end

  defp fact_words(fact) do
    %{
      unreviewed?: fact.unreviewed?,
      review: if(fact.unreviewed?, do: "unreviewed", else: "reviewed"),
      marks: fact.marks,
      statement: fact.statement,
      label: fact.label
    }
  end

  attr :approve, :string, required: true
  attr :deny, :string, required: true

  defp consequences(assigns) do
    ~H"""
    <dl class="grid grid-cols-1 overflow-hidden rounded-md border border-line text-meta">
      <div class="flex flex-col gap-0.5 bg-well px-3 py-2 desk:flex-row desk:gap-3">
        <dt class="flex shrink-0 items-center gap-1.5 font-semibold text-ink desk:w-32">
          <.icon name="hero-check-micro" class="size-3.5" /> If you approve
        </dt>
        <dd class="min-w-0 text-ink-2 wrap-anywhere">{@approve}</dd>
      </div>
      <div class="flex flex-col gap-0.5 border-t border-line px-3 py-2 desk:flex-row desk:gap-3">
        <dt class="flex shrink-0 items-center gap-1.5 font-semibold text-ink desk:w-32">
          <.icon name="hero-x-mark-micro" class="size-3.5" /> If you deny
        </dt>
        <dd class="min-w-0 text-ink-2 wrap-anywhere">{@deny}</dd>
      </div>
    </dl>
    """
  end

  # The short-name field of a production command (`Ontic.Mcpd.Cards.typed_name/1`). The server keeps the typed
  # name and draws Approve off until it matches; the .ShortName hook does
  # the same at once where the object sits in a thread's stream.
  attr :id, :string, required: true
  attr :row, :string, required: true
  attr :disabled, :boolean, required: true
  attr :short_name, :string, required: true
  attr :name, :string, default: nil
  attr :approve, :string, required: true, doc: "the Approve button's id"
  attr :events_to, :any, default: nil, doc: "the component its taps go to, the page by default"

  defp short_name(assigns) do
    ~H"""
    <form
      id={@id}
      phx-change="att_name"
      phx-target={@events_to}
      phx-submit="att_noop"
      phx-hook=".ShortName"
      data-disabled={@disabled}
      data-short-name={@short_name}
      data-approve={@approve}
      class="grid gap-1.5 rounded-md border border-line bg-well px-3 py-2.5"
    >
      <input type="hidden" name="row" value={@row} />
      <label for={@id <> "-input"} class="text-meta text-ink-2">
        This writes to a production target. Type
        <b class="font-mono text-code font-semibold whitespace-nowrap text-ink">{@short_name}</b>
        to approve.
      </label>
      <.input
        bare
        id={@id <> "-input"}
        name="name"
        value={@name}
        autocomplete="off"
        autocapitalize="off"
        spellcheck="false"
        class="w-auto font-mono"
      />
    </form>
    <script :type={Phoenix.LiveView.ColocatedHook} name=".ShortName">
      // Approve stays off until the typed name equals the short name. The
      // server draws the same; this keeps a streamed object in step.
      export default {
        mounted() { this.sync = () => this.check(); this.el.addEventListener("input", this.sync); this.check() },
        updated() { this.check() },
        destroyed() { this.el.removeEventListener("input", this.sync) },
        check() {
          const want = this.el.dataset.shortName
          const typed = this.el.querySelector("input[name=name]").value
          const button = document.getElementById(this.el.dataset.approve)
          if (button) button.disabled = this.el.hasAttribute("data-disabled") || typed !== want
        },
      }
    </script>
    """
  end

  # mcpd's rendering keeps an external call's outbound text in its editor
  # fields (jira_add_comment's comment, with no body), and the digest
  # Approve sends covers them, so the object shows every value.
  defp editor_fields(card) do
    for %{} = field <- List.wrap(card["editor"]),
        text = field_text(field["value"]),
        text != "",
        do: %{label: field["label"] || field["name"] || "Value", value: text}
  end

  defp field_text(nil), do: ""
  defp field_text(value) when is_binary(value), do: value
  defp field_text(value) when is_number(value) or is_boolean(value), do: to_string(value)

  defp field_text(value),
    do:
      value
      |> Ontic.Activity.rows(full: true)
      |> Enum.map_join("\n", fn
        {"", v, _mono?} -> v
        {k, v, _mono?} -> "#{k}: #{v}"
      end)

  # Object controls share the row on the phone.
  defp grow, do: "max-desk:flex-1"

  defp frame_class,
    do:
      "max-w-(--o-layout-object) scroll-mt-4 overflow-hidden rounded-obj border bg-raised outline-none focus-visible:ring-2 focus-visible:ring-focus"

  ## Conflicts

  @home_conflict_events %{
    keep: "att_keep",
    combine: "att_combine",
    edit: "att_combine_edit",
    save: "att_combine_save",
    cancel: "att_combine_cancel"
  }

  @doc """
  A conflict's two sides (ontic.attention.conflict_object), as Home's
  conflict object and the project's fact panel draw them. `conflict` is
  `Ontic.Attention.conflict/1`'s map. Each side shows its value, where it
  came from and when ("Slack, Oct 18"), when it was added and its review
  state, and Keep this one; no side is named by its ref. The side holding
  `current`, the fact a panel has open, carries the 2 px ink bar
  (`current_bar(:row)`). While `combine` holds text, the Combine editor
  opens under the sides, prefilled with `conflict.draft`. `values` names the item for every event (`[row: id]`
  on Home, `[item: id]` on the project page), and `events` the event
  each control sends, Home's `att_` ones by default.
  """
  attr :id, :string, required: true
  attr :conflict, :map, required: true
  attr :combine, :string, default: nil, doc: "the editor's text while Combine is open"
  attr :values, :list, required: true
  attr :events, :map, default: @home_conflict_events
  attr :down, :boolean, default: false
  attr :stack, :boolean, default: false, doc: "one side over the other at every width"
  attr :current, :string, default: nil, doc: "the id of the fact a panel has open"

  def conflict_sides(assigns) do
    assigns =
      assign(assigns,
        form: to_form(%{"text" => assigns.combine}),
        phx: phx_values(assigns.values)
      )

    ~H"""
    <div class={["grid gap-2", !@stack && "desk:grid-cols-2"]}>
      <div
        :for={side <- @conflict.sides}
        id={@id <> "-side-" <> side.key}
        aria-current={side.fact.id == @current && "true"}
        class={[
          "flex flex-col gap-1 rounded-md border border-line bg-well px-3 py-2.5",
          current_bar(:row)
        ]}
      >
        <span class="text-body-sm text-ink wrap-anywhere">{Attention.value(side.fact)}</span>
        <span id={@id <> "-from-" <> side.key} class="text-caption text-graphite">
          {side.source}, {ProjectComponents.day(side.at)} · Added {Stamp.stamp(side.fact.inserted_at)} · {side[
            :review
          ] ||
            FactComponents.review_label(side.fact, nil)}
        </span>
        <div :if={is_nil(@combine)} class="mt-auto flex justify-end pt-1.5">
          <.button
            id={@id <> "-keep-" <> side.key}
            type="button"
            size="sm"
            phx-click={@events.keep}
            phx-value-keep={side.key}
            disabled={@down}
            aria-label={"Keep this one, #{side.source}, #{ProjectComponents.day(side.at)}"}
            class="max-desk:w-full"
            {@phx}
          >
            Keep this one
          </.button>
        </div>
      </div>
    </div>
    <.form
      :if={@combine}
      for={@form}
      id={@id <> "-combine-form"}
      phx-change={@events.edit}
      phx-submit={@events.save}
      class="grid gap-1.5"
    >
      <input :for={{name, value} <- @values} type="hidden" name={name} value={value} />
      <label for={@id <> "-combine-text"} class="text-meta font-semibold text-graphite">
        Combined {@conflict.label}
      </label>
      <.input
        bare
        type="textarea"
        field={@form[:text]}
        id={@id <> "-combine-text"}
        rows="5"
        phx-debounce="blur"
        phx-mounted={JS.focus()}
      />
      <p class="text-meta text-graphite">
        Saving replaces both with this and keeps the sources of each.
      </p>
    </.form>
    """
  end

  @doc """
  A conflict's controls, for the row of controls under `conflict_sides/1`:
  Keep both and Combine, which opens the editor and leads with its icon;
  Cancel and Save with the link kind ("Save status") while it is open. All are :secondary or
  :tertiary, since a page holds at most one :primary and Home may show
  several conflicts. Combine shows only when both sides are values, since
  it writes text.
  """
  attr :id, :string, required: true
  attr :conflict, :map, required: true
  attr :combine, :string, default: nil
  attr :values, :list, required: true
  attr :events, :map, default: @home_conflict_events
  attr :down, :boolean, default: false

  def conflict_actions(assigns) do
    assigns = assign(assigns, phx: phx_values(assigns.values))

    ~H"""
    <%= if @combine do %>
      <.button
        id={@id <> "-combine-cancel"}
        type="button"
        intent={:tertiary}
        phx-click={@events.cancel}
        class={grow()}
        {@phx}
      >
        Cancel
      </.button>
      <.button
        id={@id <> "-combine-save"}
        type="submit"
        form={@id <> "-combine-form"}
        disabled={@down}
        phx-disable-with="Saving"
        class={grow()}
      >
        Save {@conflict.label}
      </.button>
    <% else %>
      <.button
        id={@id <> "-keep-both"}
        type="button"
        phx-click={@events.keep}
        phx-value-keep="both"
        disabled={@down}
        class={grow()}
        {@phx}
      >
        Keep both
      </.button>
      <.button
        :if={@conflict.draft}
        id={@id <> "-combine"}
        type="button"
        phx-click={@events.combine}
        disabled={@down}
        class={grow()}
        {@phx}
      >
        <.icon name="hero-arrows-pointing-in-mini" class="size-4" /> Combine
      </.button>
    <% end %>
    """
  end

  defp phx_values(values),
    do: Enum.map(values, fn {name, value} -> {"phx-value-#{name}", value} end)

  ## Home's objects

  @doc """
  One home object for a Waiting on you row, by its kind, on
  `Surfaces.object_card/1` or its own object for a hold. `detail` is what
  `OnticWeb.ThreadLive.Home` loaded for it (cited facts, a retry list),
  `name` the short name typed for a high-risk card, `down` whether its
  source is failing, which disables its buttons, and `now` the clock its
  "checked N min ago" reads from. With `fold`, as Home draws it in its row
  of the Waiting on you index, its title is the toggle that folds it back
  into that row.
  """
  attr :row, Row, required: true
  attr :detail, :map, default: %{}
  attr :open, :boolean, default: true
  attr :fold, :boolean, default: false, doc: "its title folds it back into its index row"
  attr :name, :string, default: nil
  attr :down, :boolean, default: false
  attr :checked, :any, default: nil, doc: "the source's last successful check"
  attr :now, :any, required: true

  attr :decision, :any, default: nil
  attr :project, :string, default: nil, doc: "the project it belongs to, attributed in its head"

  attr :events_to, :any,
    default: nil,
    doc: "the component a proposal's, a failed routine's or a quota turn's taps go to"

  attr :within, :string,
    default: "",
    doc: "what those three objects' ids start with where the page may draw them too"

  attr :chat, :map, default: nil, doc: "what card_chat/1 asks about"

  def home_object(%{row: %Row{source: :peer}} = assigns) do
    ~H"""
    <.remote_object
      chat={@chat}
      decision={@decision}
      row={@row}
      name={@name}
      down={@down}
      keeps
      fold={@fold}
      project={@project}
      combine={@detail[:combine]}
      detail={@detail}
    />
    """
  end

  def home_object(%{row: %Row{kind: :draft}, detail: detail} = assigns)
      when not is_map_key(detail, :signoff) do
    ~H"""
    <.object_card id={"object-" <> @row.id} data-kind={@row.kind}>
      <:mark><.row_who who={@row.who} /></:mark>
      <:title><.object_title id={"object-" <> @row.id} row={@row} fold={@fold} /></:title>
    </.object_card>
    """
  end

  def home_object(%{row: %Row{kind: :draft}} = assigns) do
    ~H"""
    <.signoff_object
      chat={@chat}
      id={"object-" <> @row.id}
      view={@detail.signoff}
      who={@row.who[:name] || "An agent"}
      pick={@row.who[:pick]}
      disabled={@down}
      project={@project}
      instance={here(@row.data.hold)}
      thread={@row.data[:asked_in]}
      fold={@fold && @row.id}
      snooze={SnoozeMenu.token(@row)}
    />
    """
  end

  def home_object(%{row: %Row{kind: kind}} = assigns) when kind in [:tool_hold, :field_change] do
    ~H"""
    <.hold_object
      chat={@chat}
      hold={@row.data.hold}
      who={@row.who[:name] || "An agent"}
      pick={@row.who[:pick]}
      prefix="object-"
      down={@down}
      project={@project}
      instance={here(@row.data.hold)}
      thread={@row.data[:asked_in]}
      fold={@fold && @row.id}
      snooze={SnoozeMenu.token(@row)}
    />
    """
  end

  def home_object(%{row: %Row{kind: :cross_domain}} = assigns) do
    ~H"""
    <.cross_domain_object
      chat={@chat}
      hold={@row.data.hold}
      pick={@row.who[:pick]}
      prefix="object-"
      down={@down}
      project={@project}
      instance={here(@row.data.hold)}
      thread={@row.data[:asked_in]}
      fold={@fold && @row.id}
      snooze={SnoozeMenu.token(@row)}
    />
    """
  end

  def home_object(%{row: %Row{kind: :ask}} = assigns) do
    ~H"""
    <.ask_object
      chat={@chat}
      hold={@row.data.hold}
      who={@row.who[:name] || "An agent"}
      pick={@row.who[:pick]}
      prefix="object-"
      down={@down}
      project={@project}
      instance={here(@row.data.hold)}
      thread={@row.data[:asked_in]}
      fold={@fold && @row.id}
      snooze={SnoozeMenu.token(@row)}
    />
    """
  end

  def home_object(%{row: %Row{kind: :question}} = assigns) do
    ~H"""
    <.question_object
      chat={@chat}
      hold={@row.data.hold}
      who={@row.who[:name] || "An agent"}
      pick={@row.who[:pick]}
      prefix="object-"
      down={@down}
      link={question_link(@row)}
      project={@project}
      instance={here(@row.data.hold)}
      thread={@row.data[:asked_in]}
      fold={@fold && @row.id}
      snooze={SnoozeMenu.token(@row)}
    />
    """
  end

  def home_object(%{row: %Row{kind: :card}} = assigns) do
    ~H"""
    <.card_object
      chat={@chat}
      row={@row}
      card={@row.data.card}
      name={@name}
      down={@down}
      checked={ago(@checked, @now)}
      project={@project}
      instance={Ontic.Instances.name()}
      fold={@fold}
    />
    """
  end

  def home_object(%{row: %Row{kind: kind}} = assigns) when kind in [:report, :digest] do
    facts = assigns.detail[:facts] || []

    assigns =
      assign(assigns,
        id: "object-" <> assigns.row.id,
        facts: facts,
        unreviewed: Enum.count(facts, &Attention.unreviewed?/1),
        path: assigns.detail[:path],
        routine: assigns.detail[:routine] || %{facts: [], held: %{}},
        review_path: assigns.detail[:review_path]
      )

    ~H"""
    <.object_card id={@id} data-kind={@row.kind}>
      <:mark><.row_who who={@row.who} /></:mark>
      <:title><.object_title id={@id} row={@row} fold={@fold} /></:title>
      <:lamp>
        <.project_tag :if={@project} id={@id <> "-project"} name={@project} />
        <.lamp kind="quiet">Done</.lamp>
      </:lamp>
      <:body>
        <div :if={@facts != []} id={@id <> "-facts"} class="grid gap-1.5">
          <p class="text-caption font-semibold tracking-snug text-graphite">It lists</p>
          <ul class="grid gap-1">
            <.fact_line :for={f <- @facts} id={@id <> "-fact-" <> f.ref} fact={f} />
          </ul>
        </div>
        <p :if={@row.kind == :report} class="text-meta text-graphite">
          {if @facts == [], do: "Thumbs up clears it.", else: thumbs_line(@unreviewed)}
        </p>
        <p :if={@row.kind == :digest} class="text-meta text-graphite">
          Thumbs up clears this digest but confirms none of its facts. Confirm them in the project.
        </p>
      </:body>
      <:field :if={@row.kind == :digest and @routine.facts != []}>
        <.routine_confirm
          id={@id <> "-routine"}
          row={@row.id}
          n={length(@routine.facts)}
          held={@routine.held}
          review_path={@review_path}
          down={@down}
        />
      </:field>
      <:actions :if={@path} id={@id <> "-open"} intent={:tertiary} navigate={@path}>
        Open the digest
      </:actions>
      <:actions
        id={@id <> "-thumbs"}
        type="button"
        intent={:irreversible}
        phx-click="att_thumbs"
        phx-value-row={@row.id}
        data-key-approve
        disabled={@down}
      >
        <.icon name="hero-hand-thumb-up-mini" class="size-4" /> Thumbs up
      </:actions>
    </.object_card>
    """
  end

  def home_object(%{row: %Row{kind: :conflict}} = assigns) do
    assigns =
      assign(assigns,
        id: "object-" <> assigns.row.id,
        conflict: assigns.detail[:conflict],
        combine: assigns.detail[:combine]
      )

    ~H"""
    <.object_card id={@id} raised data-kind={@row.kind}>
      <:mark><.row_who who={@row.who} /></:mark>
      <:title><.object_title id={@id} row={@row} fold={@fold} /></:title>
      <:lamp>
        <.project_tag :if={@project} id={@id <> "-project"} name={@project} />
        <.lamp kind="turn" variant={:text}>Conflict</.lamp>
      </:lamp>
      <:body>
        <.conflict_sides
          :if={@conflict}
          id={@id}
          conflict={@conflict}
          combine={@combine}
          values={[row: @row.id]}
          down={@down}
        />
      </:body>
      <:chat :if={@chat}><.card_chat id={@id} chat={@chat} class="-mx-4" /></:chat>
      <:actions
        :if={@conflict && @combine}
        id={@id <> "-combine-cancel"}
        type="button"
        intent={:tertiary}
        phx-click="att_combine_cancel"
        phx-value-row={@row.id}
      >
        Cancel
      </:actions>
      <:actions
        :if={@conflict && @combine}
        id={@id <> "-combine-save"}
        type="submit"
        form={@id <> "-combine-form"}
        disabled={@down}
        phx-disable-with="Saving"
      >
        Save {@conflict.label}
      </:actions>
      <:actions
        :if={@conflict && !@combine && @conflict.draft}
        id={@id <> "-combine"}
        type="button"
        phx-click="att_combine"
        phx-value-row={@row.id}
        disabled={@down}
      >
        <.icon name="hero-arrows-pointing-in-mini" class="size-4" /> Combine
      </:actions>
      <:actions
        :if={@conflict && !@combine}
        id={@id <> "-keep-both"}
        type="button"
        intent={if @conflict && @conflict.draft, do: :tertiary, else: :secondary}
        phx-click="att_keep"
        phx-value-row={@row.id}
        phx-value-keep="both"
        disabled={@down}
      >
        Keep both
      </:actions>
    </.object_card>
    """
  end

  def home_object(%{row: %Row{kind: :proposal}} = assigns) do
    item = assigns.row.data.item

    assigns =
      assign(assigns,
        id: assigns.within <> "object-" <> assigns.row.id,
        item: item,
        requested_domain:
          Enum.find([:work, :personal], &(to_string(&1) == item.refs["requested_domain"])),
        proposed: assigns.detail[:proposed]
      )

    ~H"""
    <.object_card id={@id} raised data-kind={@row.kind}>
      <:mark><.row_who who={@row.who} /></:mark>
      <:title><.object_title id={@id} row={@row} fold={@fold} /></:title>
      <:lamp>
        <.project_tag :if={@project} id={@id <> "-project"} name={@project} />
        <.lamp kind="turn">Your call</.lamp>
      </:lamp>
      <:body>
        <dl :if={@proposed} id={@id <> "-proposed"} class="grid gap-1 text-meta">
          <div :for={{label, value} <- @proposed} class="flex gap-3">
            <dt class="w-24 shrink-0 font-semibold text-ink">{label}</dt>
            <dd class="min-w-0 font-mono text-code break-all text-ink-2">{value}</dd>
          </div>
          <div :if={@requested_domain} class="flex gap-3">
            <dt class="w-24 shrink-0 font-semibold text-ink">Requested</dt>
            <dd><.domain_tag domain={@requested_domain} id={@id <> "-requested-domain"} /></dd>
          </div>
        </dl>
        <p :if={@item.summary != @row.title} id={@id <> "-reason"} class="text-meta text-graphite">
          {@item.summary}
        </p>
      </:body>
      <:chat :if={@chat}><.card_chat id={@id} chat={@chat} class="-mx-4" /></:chat>
      <:actions
        :if={@item.refs["board"]}
        id={@id <> "-add-work"}
        type="button"
        intent={:reversible}
        phx-click="att_proposal"
        phx-target={@events_to}
        phx-value-row={@row.id}
        phx-value-domain="work"
        disabled={@down}
      >
        Add as <.domain_tag domain={:work} class="lowercase" />
      </:actions>
      <:actions
        :if={@item.refs["board"]}
        id={@id <> "-add-personal"}
        type="button"
        intent={:reversible}
        phx-click="att_proposal"
        phx-target={@events_to}
        phx-value-row={@row.id}
        phx-value-domain="personal"
        disabled={@down}
      >
        Add as <.domain_tag domain={:personal} class="lowercase" />
      </:actions>
      <:actions
        :if={!@item.refs["board"]}
        id={@id <> "-approve"}
        type="button"
        intent={:reversible}
        phx-click="att_proposal"
        phx-target={@events_to}
        phx-value-row={@row.id}
        disabled={@down}
      >
        {proposal_button(@item.refs)}
      </:actions>
      <:actions
        id={@id <> "-skip"}
        type="button"
        intent={:tertiary}
        phx-click="att_settle"
        phx-target={@events_to}
        phx-value-row={@row.id}
        disabled={@down}
      >
        Skip
      </:actions>
    </.object_card>
    """
  end

  def home_object(%{row: %Row{kind: :agent_changed}} = assigns) do
    item = assigns.row.data.item
    fact? = is_binary(item.refs["fact_id"])

    assigns =
      assign(assigns,
        id: "object-" <> assigns.row.id,
        item: item,
        fact?: fact?
      )

    ~H"""
    <.object_card id={@id} raised data-kind={@row.kind}>
      <:mark><.row_who who={@row.who} /></:mark>
      <:title><.object_title id={@id} row={@row} fold={@fold} /></:title>
      <:lamp>
        <.project_tag :if={@project} id={@id <> "-project"} name={@project} />
        <.lamp kind="turn">Your call</.lamp>
      </:lamp>
      <:body :if={@detail[:changes] not in [nil, []]}>
        <.change_lines id={@id <> "-changes"} changes={@detail.changes} />
      </:body>
      <:chat :if={@chat}><.card_chat id={@id} chat={@chat} class="-mx-4" /></:chat>
      <:actions
        :if={@detail[:path]}
        id={@id <> "-open"}
        intent={:tertiary}
        navigate={@detail.path}
      >
        Open thread
      </:actions>
      <:actions
        :if={@detail[:outdated?]}
        id={@id <> "-restart"}
        type="button"
        intent={:tertiary}
        phx-click="att_change"
        phx-value-row={@row.id}
        phx-value-do="restart"
        disabled={@down}
      >
        Restart its sessions
      </:actions>
      <:actions
        :if={!@fact?}
        id={@id <> "-restore"}
        type="button"
        intent={:tertiary}
        phx-click="att_change"
        phx-value-row={@row.id}
        phx-value-do="restore"
        disabled={@down}
      >
        <.icon name="hero-arrow-uturn-left-mini" class="size-4" /> Restore
      </:actions>
      <:actions
        :if={!@fact?}
        id={@id <> "-settle"}
        type="button"
        phx-click="att_settle"
        phx-value-row={@row.id}
        disabled={@down}
      >
        Keep the change
      </:actions>
      <:actions
        :if={@fact?}
        id={@id <> "-override"}
        type="button"
        intent={:tertiary}
        phx-click="att_change"
        phx-value-row={@row.id}
        phx-value-do="override"
        disabled={@down}
      >
        Restore your value
      </:actions>
      <:actions
        :if={@fact?}
        id={@id <> "-confirm"}
        type="button"
        phx-click="att_change"
        phx-value-row={@row.id}
        phx-value-do="confirm"
        disabled={@down}
      >
        Confirm the change
      </:actions>
    </.object_card>
    """
  end

  def home_object(%{row: %Row{kind: :eval_change}} = assigns),
    do: OnticWeb.SweepComponents.change_card(assigns)

  def home_object(%{row: %Row{kind: :handover}} = assigns) do
    assigns =
      assign(assigns,
        id: "object-" <> assigns.row.id,
        path: assigns.detail[:path],
        sources: assigns.detail[:sources]
      )

    ~H"""
    <.object_card id={@id} raised={@sources != nil} data-kind={@row.kind}>
      <:mark><.row_who who={@row.who} /></:mark>
      <:title>
        <.object_title id={@id} row={without_sources(@row, @sources)} fold={@fold} />
      </:title>
      <:lamp>
        <.project_tag :if={@project} id={@id <> "-project"} name={@project} />
        <.lamp kind="turn">Your call</.lamp>
      </:lamp>
      <:body>
        <.proposed_sources :if={@sources} id={@id} sources={@sources} />
      </:body>
      <:actions
        :if={@path}
        id={@id <> "-open"}
        intent={if @sources, do: :tertiary, else: :secondary}
        navigate={@path}
      >
        Open the Handover tab
      </:actions>
      <:actions
        :if={@sources}
        id={@id <> "-approve"}
        type="button"
        intent={:irreversible}
        phx-click="att_approve"
        phx-value-row={@row.id}
        disabled={@down}
      >
        Approve
      </:actions>
      <:actions
        id={@id <> "-settle"}
        type="button"
        intent={:tertiary}
        phx-click="att_settle"
        phx-value-row={@row.id}
        disabled={@down}
      >
        Skip
      </:actions>
    </.object_card>
    """
  end

  def home_object(%{row: %Row{kind: :note}} = assigns) do
    item = assigns.row.data.item

    assigns =
      assign(assigns,
        id: "object-" <> assigns.row.id,
        item: item,
        place: assigns.row.data[:place],
        waits?: LeftWaiting.item?(item),
        more: note_more(item.refs["about"])
      )

    ~H"""
    <.object_card id={@id} data-kind={@row.kind}>
      <:mark><.row_who who={@row.who} /></:mark>
      <:title><.object_title id={@id} row={@row} fold={@fold} /></:title>
      <:lamp>
        <.project_tag :if={@project} id={@id <> "-project"} name={@project} />
        <.link
          :if={@row.data[:said_in] && @place}
          id={@id <> "-thread"}
          navigate={@place.path}
          title={@row.data.said_in}
          class="min-w-0 max-w-48 truncate text-caption font-medium text-graphite hover:text-ink hover:underline"
        >
          {@row.data.said_in}
        </.link>
        <.lamp :if={@waits? or @item.kind == :thread_move} kind="turn">Your call</.lamp>
        <.lamp :if={!@waits? and @item.kind != :thread_move} kind="quiet">Note</.lamp>
      </:lamp>
      <:body>
        <.left_waiting :if={@waits?} id={@id} more={@item.refs["more"]} />
        <p
          :if={@item.kind == :thread_move and @item.refs["reason"] not in [nil, ""]}
          id={@id <> "-reason"}
          class="text-body-sm text-ink-2 wrap-anywhere"
        >
          {@item.refs["reason"]}
        </p>
        <.refusal :if={@row.data[:refusal]} id={@id <> "-refusal"}>
          {@row.data.refusal} Open the thread to pick another login.
        </.refusal>
        <p :if={@more} id={@id <> "-more"} class="text-meta text-graphite">{@more}</p>
        <p
          :if={@item.kind == :unguarded_session and @item.refs["session_ended"] != true}
          id={@id <> "-ask-first"}
          class="text-meta text-graphite"
        >
          It is still running.
        </p>
        <div :if={@item.kind == :message_loop}>
          <p class="text-meta text-graphite">Messages between them are still going through.</p>
          <ul class="mt-2">
            <li :for={thread <- @row.data.threads}>
              <.link
                id={@id <> "-thread-" <> thread.id}
                navigate={~p"/sessions/#{thread.id}"}
                class="flex min-h-(--o-hit) min-w-0 items-center gap-2 rounded-md text-body-sm text-graphite hover:bg-hover hover:text-ink desk:min-h-(--o-control-sm)"
              >
                <span class="flex shrink-0"><.agent_mark mark={thread.mark} size={20} /></span>
                <span class="min-w-0 break-words py-1">Open {thread.name}</span>
                <.icon name="hero-chevron-right-micro" class="ml-auto size-3.5 shrink-0 text-icon" />
              </.link>
            </li>
          </ul>
        </div>
        <p
          :if={@row.data[:check][:at]}
          id={@id <> "-checked"}
          class="text-meta text-graphite"
        >
          Last checked {Ontic.Stamp.at(@row.data.check.at)}.
        </p>
      </:body>
      <%!-- Where its login may not run the project, the card in the thread offers another one. --%>
      <:actions
        :if={@item.kind == :thread_move}
        id={@id <> "-open"}
        intent={if(@row.data[:refusal], do: :secondary, else: :tertiary)}
        navigate={"/chat/" <> @item.refs["thread_id"]}
      >
        Open thread
      </:actions>
      <:actions
        :if={@item.kind == :thread_move}
        id={@id <> "-stay"}
        type="button"
        intent={:tertiary}
        phx-click="att_stay"
        phx-value-row={@row.id}
        disabled={@down}
      >
        Stay
      </:actions>
      <:actions
        :if={@item.kind == :thread_move and @row.data[:refusal] == nil}
        id={@id <> "-move"}
        type="button"
        intent={:reversible}
        phx-click="att_move"
        phx-value-row={@row.id}
        disabled={@down}
      >
        Move
      </:actions>
      <:actions
        :if={@place}
        id={@id <> "-open"}
        intent={if(@waits?, do: :secondary, else: :tertiary)}
        navigate={@place.path}
      >
        {@place.label}
      </:actions>
      <:actions
        :if={@item.kind != :thread_move}
        id={@id <> "-settle"}
        type="button"
        intent={if(@waits?, do: :tertiary, else: :secondary)}
        phx-click="att_settle"
        phx-value-row={@row.id}
        disabled={@down}
      >
        {LeftWaiting.settle_label(@row)}
      </:actions>
      <:actions
        :if={@row.data[:check]}
        id={@id <> "-check"}
        type="button"
        intent={:tertiary}
        phx-click="att_check"
        phx-value-row={@row.id}
        disabled={@row.data.check.running?}
      >
        <.spinner :if={@row.data.check.running?} size="sm" />
        {if(@row.data.check.running?, do: "Checking", else: "Check again")}
      </:actions>
    </.object_card>
    """
  end

  def home_object(%{row: %Row{kind: :quota, data: data}} = assigns) do
    assigns =
      assign(assigns,
        id: assigns.within <> "object-" <> assigns.row.id,
        session: data.session,
        retry: assigns.detail[:retry],
        path: data[:path]
      )

    ~H"""
    <.quota_card
      id={@id}
      row={@row}
      fold={@fold}
      session={@session}
      retry={@retry}
      path={@path}
      off?={@down}
      events_to={@events_to}
    />
    """
  end

  def home_object(%{row: %Row{kind: :decision_ask}} = assigns) do
    data = assigns.row.data

    options =
      ThreadTrustComponents.normalize_decision_options(data[:options] || [])

    assigns =
      assign(assigns,
        id: "object-" <> assigns.row.id,
        data: data,
        options: options
      )

    ~H"""
    <.object_card id={@id} raised data-kind={@row.kind}>
      <:mark><.row_who who={@row.who} /></:mark>
      <:title><.object_title id={@id} row={@row} fold={@fold} ref={@data.hold.ref} /></:title>
      <:lamp>
        <.project_tag :if={@project} id={@id <> "-project"} name={@project} />
        <.lamp kind="turn">Decision</.lamp>
        <.card_tools id={@id} hold={@data.hold} />
      </:lamp>
      <:body>
        <.agent_words
          :if={@data[:question]}
          id={@id <> "-question"}
          text={About.words(@data.question, @data.hold)}
          from={@data.hold.instance}
        />
        <.about_tiles id={@id} hold={@data.hold} />
        <.agent_words
          :if={@data[:impact]}
          id={@id <> "-impact"}
          text={About.words(@data.impact, @data.hold)}
          from={@data.hold.instance}
          class="text-meta text-ink-2"
        />
        <p :if={@data[:recommendation]} class="text-meta text-graphite wrap-anywhere">
          Recommended choice · <.line_words text={@data.recommendation} from={@data.hold.instance} />
        </p>
        <ul :if={Enum.any?(@options, & &1.summary)} class="grid gap-1 text-meta text-graphite">
          <li
            :for={opt <- @options}
            :if={opt.summary}
            class="whitespace-pre-line wrap-anywhere"
            phx-no-format
          ><strong class="font-semibold text-ink-2">{opt.label}</strong> · <.line_words text={opt.summary} from={@data.hold.instance} /></li>
        </ul>
        <ThreadTrustComponents.act_lines id={@id} options={@options} />
        <ThreadTrustComponents.act_refused id={@id} hold={@data.hold} />
      </:body>
      <:chat><.card_chat id={@id} chat={@chat} class="-mx-4" /></:chat>
      <:note><.own_words id={@id} hold={@data.hold} /></:note>
      <:actions
        id={@id <> "-dismiss"}
        type="button"
        intent={:tertiary}
        phx-click="att_deny"
        phx-value-row={@row.id}
        disabled={@down}
        class="max-desk:order-last desk:mr-auto desk:-ml-2.5"
      >
        Dismiss
      </:actions>
      <:actions
        id={@id <> "-send"}
        type="button"
        alike
        phx-click="att_decide"
        phx-value-row={@row.id}
        phx-value-choice=""
        disabled={@down}
        data-send-words
      >
        Send as my answer
      </:actions>
      <:actions
        :for={{opt, idx} <- Enum.with_index(@options)}
        id={"#{@id}-opt-#{idx}"}
        type="button"
        intent={ThreadTrustComponents.option_intent(@options, @data[:recommendation], opt.label)}
        alike
        phx-click="att_decide"
        phx-value-row={@row.id}
        phx-value-choice={opt.label}
        disabled={@down or ThreadTrustComponents.option_off?(opt)}
      >
        {opt.label}
      </:actions>
      <:actions :if={@data[:path]} id={@id <> "-open"} intent={:tertiary} navigate={@data.path}>
        Open thread
      </:actions>
    </.object_card>
    """
  end

  def home_object(
        %{row: %Row{kind: :routine_proposal, data: %{hold: %{payload: %{"runs" => "command"}}}}} =
          assigns
      ) do
    assigns = assign(assigns, id: "object-" <> assigns.row.id, data: assigns.row.data)

    ~H"""
    <.object_card id={@id} raised banded data-kind={@row.kind}>
      <:mark><.row_who who={@row.who} /></:mark>
      <:title><.object_title id={@id} row={@row} fold={@fold} ref={@data.hold.ref} /></:title>
      <:lamp>
        <.project_tag :if={@project} id={@id <> "-project"} name={@project} />
        <.peer_place id={@id} instance={here(@data.hold)} thread={@data[:asked_in]} />
        <.lamp kind="turn">Routine</.lamp>
        <.card_tools id={@id} hold={@data.hold} />
      </:lamp>
      <:body>
        <.command_approval
          chat={@chat}
          id={@id <> "-command"}
          hold={@data.hold}
          who={@row.who[:name] || "The agent"}
          row={@row.id}
          path={@data[:path]}
          down={@down}
        />
      </:body>
    </.object_card>
    """
  end

  def home_object(%{row: %Row{kind: :routine_proposal}} = assigns) do
    data = assigns.row.data
    cron = data[:cron]

    cadence =
      if is_binary(cron) and cron != "" do
        OnticWeb.Components.ScheduleComponents.schedule_phrase(cron)
      else
        data[:cadence]
      end

    assigns = assign(assigns, id: "object-" <> assigns.row.id, data: data, cadence: cadence)

    ~H"""
    <.object_card id={@id} raised data-kind={@row.kind}>
      <:mark><.row_who who={@row.who} /></:mark>
      <:title><.object_title id={@id} row={@row} fold={@fold} ref={@data.hold.ref} /></:title>
      <:lamp>
        <.project_tag :if={@project} id={@id <> "-project"} name={@project} />
        <.peer_place id={@id} instance={here(@data.hold)} thread={@data[:asked_in]} />
        <.lamp kind="turn">Routine</.lamp>
        <.card_tools id={@id} hold={@data.hold} />
      </:lamp>
      <:body>
        <p class="text-meta text-ink-2">
          {@cadence}<span :if={@data[:agent_name]}> · {@data.agent_name}</span>
        </p>
        <.agent_words
          :if={@data[:reason]}
          id={@id <> "-reason"}
          text={@data.reason}
          from={@data.hold.instance}
        />
        <.routine_words :if={@data[:prompt]} id={@id <> "-prompt"} text={@data.prompt} />
      </:body>
      <:chat><.card_chat id={@id} chat={@chat} class="-mx-4" /></:chat>
      <:note><.own_words id={@id} hold={@data.hold} note_only? /></:note>
      <:actions
        id={@id <> "-deny"}
        type="button"
        intent={:tertiary}
        phx-click="att_deny"
        phx-value-row={@row.id}
        disabled={@down}
        class="max-desk:order-last desk:mr-auto desk:-ml-2.5"
      >
        Dismiss
      </:actions>
      <:actions
        id={@id <> "-approve"}
        type="button"
        intent={:secondary}
        phx-click="att_approve"
        phx-value-row={@row.id}
        disabled={@down}
      >
        Approve routine
      </:actions>
      <:actions :if={@data[:path]} id={@id <> "-open"} intent={:tertiary} navigate={@data.path}>
        Open thread
      </:actions>
    </.object_card>
    """
  end

  def home_object(%{row: %Row{kind: :pm_proposal}} = assigns) do
    data = assigns.row.data
    prop = data[:proposal]
    assigns = assign(assigns, id: "object-" <> assigns.row.id, data: data, prop: prop)

    ~H"""
    <.object_card id={@id} raised data-kind={@row.kind}>
      <:mark><.row_who who={@row.who} /></:mark>
      <:title><.object_title id={@id} row={@row} fold={@fold} /></:title>
      <:lamp>
        <.project_tag :if={@project} id={@id <> "-project"} name={@project} />
        <.lamp kind="turn">Proposal</.lamp>
      </:lamp>
      <:body>
        <.proposal_lines :if={@prop} id={@id} proposal={@prop} />
      </:body>
      <:chat :if={@chat}><.card_chat id={@id} chat={@chat} class="-mx-4" /></:chat>
      <:actions
        id={@id <> "-accept"}
        type="button"
        intent={:secondary}
        phx-click="att_approve"
        phx-value-row={@row.id}
        disabled={@down}
      >
        Accept
      </:actions>
      <:actions
        id={@id <> "-dismiss"}
        type="button"
        intent={:tertiary}
        phx-click="att_deny"
        phx-value-row={@row.id}
        disabled={@down}
      >
        Dismiss
      </:actions>
      <:actions :if={@data[:path]} id={@id <> "-open"} intent={:tertiary} navigate={@data.path}>
        Open thread
      </:actions>
    </.object_card>
    """
  end

  def home_object(%{row: %Row{kind: :failed_commitment}} = assigns) do
    data = assigns.row.data
    c = data[:commitment]
    assigns = assign(assigns, id: "object-" <> assigns.row.id, data: data, c: c)

    ~H"""
    <.object_card id={@id} raised data-kind={@row.kind}>
      <:mark><.row_who who={@row.who} /></:mark>
      <:title><.object_title id={@id} row={@row} fold={@fold} /></:title>
      <:lamp>
        <.lamp kind="stuck">{Presence.word(:stuck)}</.lamp>
      </:lamp>
      <:body>
        <.failure
          id={@id <> "-failure"}
          failure={
            Ontic.Diagnose.failure(
              what: "Delivering commitment #{@row.title}",
              error: @data[:error] || (@c && Map.get(@c, :failure)) || "Commitment failed.",
              at: DateTime.utc_now(),
              records: if(@c && Map.get(@c, :id), do: [{"commitment", @c.id}], else: []),
              modules: ["Ontic.Workers.Commitment", "Ontic.Workers.Handoffs"],
              page: "/"
            )
          }
        >
          {@data[:error] || (@c && Map.get(@c, :failure)) || "Commitment could not proceed."}
        </.failure>
      </:body>
      <:actions
        id={@id <> "-retry"}
        type="button"
        intent={:secondary}
        phx-click="att_retry"
        phx-value-row={@row.id}
        disabled={@down}
      >
        Retry
      </:actions>
      <:actions
        id={@id <> "-dismiss"}
        type="button"
        intent={:tertiary}
        phx-click="att_deny"
        phx-value-row={@row.id}
        disabled={@down}
      >
        Dismiss
      </:actions>
      <:actions :if={@data[:path]} id={@id <> "-open"} intent={:tertiary} navigate={@data.path}>
        Open thread
      </:actions>
    </.object_card>
    """
  end

  def home_object(%{row: %Row{kind: :paused_watch}} = assigns) do
    data = assigns.row.data
    w = data[:watch]
    held? = w && w.held == :budget
    assigns = assign(assigns, id: "object-" <> assigns.row.id, data: data, w: w, held?: held?)

    ~H"""
    <.object_card id={@id} raised data-kind={@row.kind}>
      <:mark><.row_who who={@row.who} /></:mark>
      <:title><.object_title id={@id} row={@row} fold={@fold} /></:title>
      <:lamp>
        <.lamp kind="turn">{if @held?, do: "Held", else: "Paused"}</.lamp>
      </:lamp>
      <:body>
        <p :if={@w} class="text-body-sm text-ink-2">
          {OnticWeb.Components.ScheduleComponents.watch_when(@w)}
        </p>
        <p :if={@w && @w.stop_condition} class="text-meta text-graphite wrap-anywhere">
          Until {@w.stop_condition}.
        </p>
      </:body>
      <:actions
        :if={!@held?}
        id={@id <> "-keep"}
        type="button"
        intent={:secondary}
        phx-click="att_keep_watch"
        phx-value-row={@row.id}
        disabled={@down}
      >
        Keep timer
      </:actions>
      <:actions
        id={@id <> "-stop"}
        type="button"
        intent={:tertiary}
        phx-click="att_stop_watch"
        phx-value-row={@row.id}
        disabled={@down}
      >
        Stop timer
      </:actions>
      <:actions :if={@data[:path]} id={@id <> "-open"} intent={:tertiary} navigate={@data.path}>
        Open thread
      </:actions>
    </.object_card>
    """
  end

  def home_object(%{row: %Row{kind: :failed_routine}} = assigns) do
    data = assigns.row.data
    s = data[:schedule]
    run = data[:run]

    assigns =
      assign(assigns,
        id: assigns.within <> "object-" <> assigns.row.id,
        data: data,
        s: s,
        run: run
      )

    ~H"""
    <.object_card id={@id} raised data-kind={@row.kind}>
      <:mark><.row_who who={@row.who} /></:mark>
      <:title><.object_title id={@id} row={@row} fold={@fold} /></:title>
      <:lamp>
        <.lamp kind="stuck">{Presence.word(:stuck)}</.lamp>
      </:lamp>
      <:body>
        <.failure
          id={@id <> "-failure"}
          failure={
            Ontic.Diagnose.failure(
              what: "Sending routine #{@row.title}",
              error: @data[:error] || (@run && @run.error) || "Routine run failed.",
              at: (@run && @run.started_at) || DateTime.utc_now(),
              records:
                Enum.reject(
                  [
                    if(@s, do: {"schedule", @s.id}),
                    if(@run, do: {"schedule run", @run.id})
                  ],
                  &is_nil/1
                ),
              modules: ["Ontic.Jobs.ScheduleTick", "Ontic.Schedules"],
              page: "/schedules"
            )
          }
        >
          {@data[:error] || (@run && @run.error) || "Routine failed to run."}
        </.failure>
      </:body>
      <:actions
        id={@id <> "-run"}
        type="button"
        intent={:secondary}
        phx-click="att_retry"
        phx-target={@events_to}
        phx-value-row={@row.id}
        disabled={@down}
      >
        Run now
      </:actions>
      <:actions
        id={@id <> "-dismiss"}
        type="button"
        intent={:tertiary}
        phx-click="att_deny"
        phx-target={@events_to}
        phx-value-row={@row.id}
        disabled={@down}
      >
        Dismiss
      </:actions>
      <:actions id={@id <> "-schedules"} intent={:tertiary} navigate="/schedules">
        Open schedules
      </:actions>
    </.object_card>
    """
  end

  def home_object(%{row: %Row{kind: :failed_command, data: data}} = assigns) do
    assigns =
      assign(assigns,
        id: "object-" <> assigns.row.id,
        routine: data.routine,
        run: data.run,
        said: data.said,
        undelivered?: data.said != nil and data.said.tell == "failed",
        told: failure_told(data)
      )

    ~H"""
    <.object_card id={@id} raised data-kind={@row.kind}>
      <:mark><.row_who who={@row.who} /></:mark>
      <:title><.object_title id={@id} row={@row} fold={@fold} /></:title>
      <:lamp>
        <.project_tag :if={@project} id={@id <> "-project"} name={@project} />
        <.lamp kind="stuck">Failing</.lamp>
      </:lamp>
      <:body>
        <.failure id={@id <> "-failure"} failure={command_failure(@routine, @run)}>
          {failing_words(@routine, @run)}
        </.failure>
        <.last_line :if={@run && @run.last_line} id={@id <> "-line"} text={@run.last_line} />
        <.exact_words :if={@said && @said.result} id={@id <> "-text"} text={@said.result} />
        <p :if={@told} id={@id <> "-told"} class="text-meta text-graphite wrap-anywhere">{@told}</p>
      </:body>
      <:actions
        id={@id <> "-log"}
        intent={:secondary}
        navigate={if @run, do: Run.path(@run), else: Routine.path(@routine)}
      >
        {if @run, do: "Open the log", else: "Open routine"}
      </:actions>
      <:actions
        id={@id <> "-run"}
        type="button"
        intent={:tertiary}
        phx-click="att_retry"
        phx-value-row={@row.id}
        disabled={@down}
      >
        Run now
      </:actions>
      <:actions
        :if={@undelivered?}
        id={@id <> "-send"}
        type="button"
        intent={:tertiary}
        phx-click="att_send_again"
        phx-value-row={@row.id}
        disabled={@down}
      >
        Send again
      </:actions>
      <:actions
        id={@id <> "-dismiss"}
        type="button"
        intent={:tertiary}
        phx-click="att_deny"
        phx-value-row={@row.id}
        disabled={@down}
      >
        Dismiss
      </:actions>
    </.object_card>
    """
  end

  def home_object(%{row: %Row{kind: :command_result, data: data}} = assigns) do
    {headline, text} = Commands.split(data.run.result)

    assigns =
      assign(assigns,
        id: "object-" <> assigns.row.id,
        routine: data.routine,
        run: data.run,
        headline: headline,
        text: text,
        undelivered?: data.run.tell == "failed",
        told: undelivered(data.run, data.reader)
      )

    ~H"""
    <.object_card id={@id} raised data-kind={@row.kind}>
      <:mark><.row_who who={@row.who} /></:mark>
      <:title><.object_title id={@id} row={@row} fold={@fold} /></:title>
      <:lamp>
        <.project_tag :if={@project} id={@id <> "-project"} name={@project} />
        <.lamp kind="turn">Result</.lamp>
      </:lamp>
      <:body>
        <.result_lines id={@id} name={@routine.name} run={@run} headline={@headline} text={@text} />
        <p :if={@told} id={@id <> "-told"} class="text-meta text-graphite wrap-anywhere">{@told}</p>
      </:body>
      <:actions
        id={@id <> "-open"}
        intent={if @undelivered?, do: :tertiary, else: :secondary}
        navigate={Run.path(@run)}
      >
        Open run
      </:actions>
      <:actions
        :if={@undelivered?}
        id={@id <> "-send"}
        type="button"
        intent={:secondary}
        phx-click="att_send_again"
        phx-value-row={@row.id}
        disabled={@down}
      >
        Send again
      </:actions>
      <:actions
        id={@id <> "-dismiss"}
        type="button"
        intent={:tertiary}
        phx-click="att_deny"
        phx-value-row={@row.id}
        disabled={@down}
      >
        Dismiss
      </:actions>
    </.object_card>
    """
  end

  def home_object(%{row: %Row{kind: :errored_pr_watch}} = assigns) do
    data = assigns.row.data
    w = data[:pr_watch]
    pr_url = if w, do: "https://github.com/#{w.repo_slug}/pull/#{w.pr_number}"
    prs_path = if w, do: "/prs?item=#{w.id}", else: "/prs"
    stoppable? = w != nil and w.status in [:active, :paused, :errored]

    diagnose_what =
      if w,
        do: "Polling pull request #{w.repo_slug} ##{w.pr_number}",
        else: "Polling pull request"

    assigns =
      assign(assigns,
        id: "object-" <> assigns.row.id,
        data: data,
        w: w,
        pr_url: pr_url,
        prs_path: prs_path,
        stoppable?: stoppable?,
        diagnose_what: diagnose_what
      )

    ~H"""
    <.object_card id={@id} raised data-kind={@row.kind}>
      <:mark><.row_who who={@row.who} /></:mark>
      <:title><.object_title id={@id} row={@row} fold={@fold} /></:title>
      <:lamp>
        <.lamp kind="stuck">{Presence.word(:stuck)}</.lamp>
      </:lamp>
      <:body>
        <.failure
          id={@id <> "-failure"}
          failure={
            Ontic.Diagnose.failure(
              what: @diagnose_what,
              error: @data[:error] || (@w && @w.error) || "Could not check this pull request.",
              at: (@w && @w.last_checked_at) || DateTime.utc_now(),
              records: if(@w, do: [{"pr_watch", @w.id}], else: []),
              modules: ["Ontic.PrWatcher", "Ontic.PrWatcher.Poller"],
              page: "/prs"
            )
          }
        >
          {@data[:error] || (@w && @w.error) || "Could not check this pull request on GitHub."}
        </.failure>
      </:body>
      <:actions id={@id <> "-prs"} intent={:secondary} navigate={@prs_path}>
        Open in Pull requests
      </:actions>
      <:actions :if={@data[:path]} id={@id <> "-open"} intent={:tertiary} navigate={@data.path}>
        Open thread
      </:actions>
      <:actions
        :if={@pr_url}
        id={@id <> "-pr"}
        intent={:tertiary}
        href={@pr_url}
        target="_blank"
        rel="noopener noreferrer"
      >
        Open pull request
      </:actions>
      <:actions
        :if={@stoppable?}
        id={@id <> "-stop"}
        type="button"
        intent={:tertiary}
        phx-click="att_stop_pr_watch"
        phx-value-row={@row.id}
        disabled={@down}
      >
        Stop watching
      </:actions>
    </.object_card>
    """
  end

  def home_object(%{row: %Row{kind: :failed_login}} = assigns) do
    data = assigns.row.data
    login = data[:login]

    assigns =
      assign(assigns,
        id: "object-" <> assigns.row.id,
        error: data[:error] || "The last reads failed.",
        login: login
      )

    ~H"""
    <.object_card id={@id} raised data-kind={@row.kind}>
      <:mark><.row_who who={@row.who} /></:mark>
      <:title><.object_title id={@id} row={@row} fold={@fold} /></:title>
      <:lamp>
        <.lamp kind="stuck">{Presence.word(:stuck)}</.lamp>
      </:lamp>
      <:body>
        <.failure
          id={@id <> "-failure"}
          failure={
            Ontic.Diagnose.failure(
              what: @row.title,
              error: @error,
              at: @row.at || DateTime.utc_now(),
              records: if(@login, do: [{"event_source", @login.id}], else: []),
              modules: ["Ontic.Events", "Ontic.Jobs.EventPoll"],
              page: "/settings/services"
            )
          }
        >
          {@error}
        </.failure>
        <p class="text-meta text-graphite">
          Agents that listen to it hear nothing new until it works again. Ontic tries every minute.
        </p>
      </:body>
      <:actions
        id={@id <> "-services"}
        intent={:secondary}
        navigate={"/settings/services" <> if(@login, do: "?service=" <> @login.provider, else: "")}
      >
        Open Services
      </:actions>
      <:actions
        id={@id <> "-mark"}
        type="button"
        intent={:tertiary}
        phx-click="att_ack"
        phx-value-row={@row.id}
        phx-value-how="mark"
        disabled={@down}
      >
        Mark handled
      </:actions>
    </.object_card>
    """
  end

  def home_object(%{row: %Row{kind: :stuck_session}} = assigns) do
    data = assigns.row.data
    s = data[:session]
    assigns = assign(assigns, id: "object-" <> assigns.row.id, data: data, s: s)

    ~H"""
    <.object_card id={@id} raised data-kind={@row.kind}>
      <:mark><.row_who who={@row.who} /></:mark>
      <:title><.object_title id={@id} row={@row} fold={@fold} /></:title>
      <:lamp>
        <.lamp kind="stuck">{Presence.word(:stuck)}</.lamp>
      </:lamp>
      <:body>
        <.failure
          id={@id <> "-failure"}
          failure={
            Ontic.Diagnose.failure(
              what: "Session for #{@row.title}",
              error: @data[:error] || "The session stopped unexpectedly.",
              at: (@s && @s.updated_at) || DateTime.utc_now(),
              records: if(@s, do: [{"session", @s.id}], else: []),
              modules: ["Ontic.Runtime.Session", "Ontic.Runtime"],
              page: @data[:path] || "/"
            )
          }
        >
          {@data[:error] || "The session stopped before finishing."}
        </.failure>
      </:body>
      <:actions
        :if={@data[:start?] || @data[:again?]}
        id={@id <> "-start"}
        type="button"
        intent={:secondary}
        phx-click="att_retry"
        phx-value-row={@row.id}
        disabled={@down}
      >
        {if(@data[:again?], do: "Try again", else: "Start it again")}
      </:actions>
      <:actions
        :if={@data[:path]}
        id={@id <> "-open"}
        intent={if(@data[:start?] || @data[:again?], do: :tertiary, else: :secondary)}
        navigate={@data.path}
      >
        Open thread
      </:actions>
      <:actions
        id={@id <> "-mark"}
        type="button"
        intent={:tertiary}
        phx-click="att_ack"
        phx-value-row={@row.id}
        phx-value-how="mark"
        disabled={@down}
      >
        Dismiss
      </:actions>
    </.object_card>
    """
  end

  # A turn that hit its quota, of this machine or of a linked one (`instance`). `retry` is nil
  # while the logins are read, and `:unknown` when a linked machine does not say.
  attr :id, :string, required: true
  attr :row, Row, required: true
  attr :fold, :boolean, default: false
  attr :session, :map, required: true, doc: "what ended, or nil from an older release"
  attr :retry, :any, required: true
  attr :path, :string, required: true
  attr :off?, :boolean, required: true
  attr :events_to, :any, required: true
  attr :instance, :string, default: nil
  attr :thread, :map, default: nil
  attr :project, :string, default: nil
  attr :note, :string, default: nil
  attr :mark?, :boolean, default: true

  defp quota_card(assigns) do
    allowed = if is_map(assigns.retry), do: assigns.retry.allowed, else: []
    assigns = assign(assigns, allowed: allowed)

    ~H"""
    <.object_card id={@id} raised={not @off? or @instance == nil} data-kind={@row.kind}>
      <:mark><.row_who who={@row.who} /></:mark>
      <:title><.object_title id={@id} row={@row} fold={@fold} /></:title>
      <:lamp>
        <.project_tag :if={@instance && @project} id={@id <> "-project"} name={@project} />
        <.peer_place :if={@instance} id={@id} instance={@instance} thread={@thread} />
        <.lamp kind="stuck" id={@id <> "-lamp"}>
          {Presence.word(:stuck)}
        </.lamp>
      </:lamp>
      <:body>
        <.quota_reason :if={@session} id={@id <> "-reason"} session={@session} />
        <p :if={@retry != :unknown} class="text-meta text-graphite">
          Retry starts a new session and passes it what the turn was doing.
        </p>
        <p :if={@retry == nil} class="flex items-center gap-2 text-meta text-graphite">
          <.spinner /> Checking which profiles have headroom
        </p>
        <p :if={is_map(@retry) and @allowed == []} class="text-meta text-graphite">
          No other profile can run this agent.
        </p>
        <.remote_note :if={@instance} id={@id <> "-note"} note={@note} />
      </:body>
      <:actions
        :for={{p, idx} <- Enum.with_index(@allowed)}
        id={@id <> "-retry-" <> Row.dom_id([p.harness, p.profile])}
        type="button"
        intent={if idx == 0, do: :secondary, else: :tertiary}
        phx-click="att_retry"
        phx-target={@events_to}
        phx-value-row={@row.id}
        phx-value-pair={"#{p.harness}:#{p.profile}"}
        disabled={@off?}
      >
        <.icon name="hero-arrow-path-mini" class="size-4" /> Retry on {p.label}
        <.badge :if={p.headroom} tone={:quiet}>{round(p.headroom)}% left</.badge>
      </:actions>
      <:actions
        :if={@path}
        id={@id <> "-open"}
        intent={:tertiary}
        navigate={@path}
      >
        Open thread
      </:actions>
      <:actions
        :if={@mark?}
        id={@id <> if(@instance, do: "-mark_handled", else: "-mark")}
        type="button"
        intent={:tertiary}
        phx-click={if @instance, do: "att_remote", else: "att_ack"}
        phx-target={@events_to}
        phx-value-row={@row.id}
        phx-value-how={unless @instance, do: "mark"}
        phx-value-decision={if @instance, do: "mark_handled"}
        disabled={@off?}
      >
        Mark handled
      </:actions>
    </.object_card>
    """
  end

  attr :id, :string, required: true
  attr :session, :map, required: true

  # What ended the turn, naming the harness and profile by their marks.
  defp quota_reason(%{session: %{end_reason: :quota}} = assigns) do
    ~H"""
    <p id={@id} class="text-body-sm text-ink" phx-no-format><.harness_name harness={@session.harness} /><%= if @session.profile do %> <.profile_tag profile={@session.profile} domain={@session.domain} /><% end %> {reset_line(@session)}</p>
    """
  end

  defp quota_reason(assigns) do
    ~H"""
    <p id={@id} class="text-body-sm text-ink" phx-no-format>Sign in to <.harness_name harness={@session.harness} /><%= if @session.profile do %> <.profile_tag profile={@session.profile} domain={@session.domain} /><% end %> again, or retry on another profile below.</p>
    """
  end

  defp reset_line(%{reset_at: nil}), do: "gave no reset time."
  defp reset_line(session), do: "resets #{Stamp.at(session.reset_at)}."

  # What a note leaves open: whether Ontic runs well now after it started again, and what
  # to do about a full disk.
  defp note_more(about) when about in ["restart_storm", "database_started"] do
    {up, _since_last} = :erlang.statistics(:wall_clock)
    at = DateTime.add(DateTime.utc_now(), -up, :millisecond)

    if up >= to_timeout(minute: 10),
      do: "Ontic runs well now. Its last start was #{Stamp.at(at)}.",
      else: "Ontic runs now. It started #{Stamp.at(at)}."
  end

  defp note_more("low_disk") do
    "Delete what you no longer need there, such as old downloads, builds and containers. " <>
      "This goes away by itself once there is room."
  end

  defp note_more(_about), do: nil

  defp thumbs_line(0), do: "Thumbs up clears it. Its facts are already reviewed."
  defp thumbs_line(1), do: "Thumbs up clears it and confirms its one unreviewed fact."
  defp thumbs_line(n), do: "Thumbs up clears it and confirms its #{n} unreviewed facts."

  defp proposal_button(%{"link_kind_key" => _}), do: "Add this link kind"
  defp proposal_button(%{"kind_key" => _}), do: "Add this kind"
  defp proposal_button(_refs), do: "Approve"

  defp ago(nil, _now), do: nil
  defp ago(at, now), do: Attention.checked_ago(at, now)

  ## Command routines on Home

  defp failing_words(routine, %Run{} = run) do
    case routine.failed_runs do
      n when n > 1 ->
        "#{ended_words(run)} #{n} runs in a row since #{Stamp.stamp(routine.failing_since)}."

      _one ->
        ended_words(run)
    end
  end

  defp failing_words(%{missed_runs: n} = routine, nil) when n > 0,
    do: "It missed its last #{n} slots. #{last_good(routine.last_success_at)}"

  defp failing_words(_routine, nil), do: "Its last run failed."

  defp last_good(nil), do: "It has had no good run yet."
  defp last_good(at), do: "Last good run #{Stamp.at(at)}."

  # "Exit code 1 after 33 min.", or the run's own reason, which can be two sentences.
  defp ended_words(%Run{reason: "Exit code " <> _ = reason, started_at: %DateTime{}} = run) do
    took = DateTime.diff(run.finished_at, run.started_at, :millisecond)
    "#{String.trim_trailing(reason, ".")} after #{Ontic.Activity.duration(took)}."
  end

  defp ended_words(%Run{reason: reason}), do: reason || "It failed."

  defp failure_told(%{said: %Run{tell: "failed"} = said, reader: reader}),
    do: undelivered(said, reader)

  defp failure_told(%{run: %Run{tell: "pending"}}), do: nil

  defp failure_told(%{agent: agent, routine: %{failure_told_at: %DateTime{} = at}})
       when is_binary(agent),
       do: "#{agent} was told #{Stamp.at(at)}."

  defp failure_told(_data), do: nil

  defp undelivered(%Run{tell: "failed", tell_error: error}, reader),
    do: String.trim("It did not reach #{reader || "its agent"}. #{error}")

  defp undelivered(_run, _reader), do: nil

  defp command_failure(routine, run) do
    error = if run, do: run.reason, else: failing_words(routine, run)

    Ontic.Diagnose.failure(
      what: "The command routine #{routine.name}",
      error:
        Enum.join(
          [String.trim_trailing(error || "", ".") | List.wrap(run && run.last_line)],
          ": "
        ),
      at: (run && run.finished_at) || routine.failing_since,
      records: [{"command routine", routine.id}, {"command run", run && run.id}],
      modules: ["Ontic.CommandRoutines", "Ontic.CommandRoutines.Runner"],
      page: if(run, do: Run.path(run), else: Routine.path(routine))
    )
  end

  # A home object's title: what the row says, and with `fold` the toggle
  # that folds the object back into its Waiting on you row. Its chevron
  # shows only on a card with a body, since a one-row card hides nothing.
  attr :id, :string, required: true
  attr :row, Row, required: true
  attr :fold, :boolean, default: false
  attr :ref, :string, default: nil, doc: "an id shown muted after the title"

  @doc "The title of an object on Home, a link to its row's fold in the list."
  def object_title(%{fold: true} = assigns) do
    ~H"""
    <button
      id={@id <> "-toggle"}
      type="button"
      phx-click="att_toggle"
      phx-value-row={@row.id}
      aria-expanded="true"
      data-row-toggle
      class="group flex min-w-0 max-w-full cursor-pointer items-start gap-1.5 text-left max-desk:-my-2.5 max-desk:py-2.5 desk:items-center"
    >
      <b class="min-w-0 break-words wrap-anywhere text-body font-semibold text-ink">
        {@row.title} <.ref_after :if={@ref} ref={@ref} />
      </b>
      <.icon
        name="hero-chevron-up-micro"
        class="mt-0.5 size-3.5 shrink-0 text-icon group-hover:text-ink desk:mt-0 group-data-[rows=1]/card:hidden"
      />
    </button>
    """
  end

  def object_title(assigns) do
    ~H"""
    <b class="min-w-0 text-body font-semibold wrap-anywhere text-ink">
      {@row.title} <.ref_after :if={@ref} ref={@ref} />
    </b>
    """
  end

  # When its source last answered, in the head from sm up; the body says
  # it on the phone.
  attr :id, :string, required: true
  attr :age, :string, required: true

  defp checked_age(assigns) do
    ~H"""
    <span id={@id <> "-checked"} class="hidden shrink-0 text-caption text-graphite sm:inline">
      {@age}
    </span>
    """
  end

  # Where an object came from: its thread, which opens here, and its machine.
  attr :id, :string, required: true
  attr :instance, :string, required: true
  attr :thread, :map, default: nil

  defp peer_place(assigns) do
    ~H"""
    <.link
      :if={@thread[:name]}
      id={@id <> "-thread"}
      navigate={@thread.path}
      title={@thread.name}
      class="min-w-0 max-w-48 truncate text-caption font-medium text-graphite hover:text-ink hover:underline"
    >
      {@thread.name}
    </.link>
    <.instance_tag id={@id <> "-instance"} name={@instance} />
    """
  end

  # Quiet project attribution beside the machine tag and status lamp in an
  # open approval card's head (STYLE.md: project glyph, never an agent mark).
  attr :id, :string, default: nil
  attr :name, :string, required: true

  defp project_tag(assigns) do
    ~H"""
    <span
      id={@id}
      data-project={@name}
      class="inline-flex min-w-0 max-w-36 items-center gap-1 text-caption font-medium text-graphite"
    >
      <Glyphs.kind_glyph kind={:project} class="size-3.5 shrink-0 text-icon" />
      <span class="truncate">{@name}</span>
    </span>
    """
  end

  @doc """
  An mcpd card no Ontic hold owns, as Home draws it: what it calls and
  why, its body and editor fields as mcpd will run them, If you approve
  and If you deny, the short-name field on a production command, and Deny and
  Approve. A production command with a name nobody can type says only that it
  writes to production. A peer's card (`instance`) tags its machine, and `note` says
  why its buttons are off.
  """
  attr :row, Row, required: true
  attr :card, :map, required: true
  attr :name, :string, default: nil
  attr :down, :boolean, default: false
  attr :checked, :string, default: nil
  attr :instance, :string, default: nil
  attr :thread, :map, default: nil, doc: "the thread it came from, by name and path"
  attr :project, :string, default: nil
  attr :note, :string, default: nil
  attr :fold, :boolean, default: false, doc: "its title folds it back into its index row"
  attr :events_to, :any, default: nil, doc: "the component its taps go to, the page by default"

  attr :within, :string,
    default: "",
    doc: "what its ids start with where the page may draw it too"

  attr :chat, :map, default: nil, doc: "what card_chat/1 asks about"

  def card_object(assigns) do
    card = assigns.card
    wanted = Cards.typed_name(card)

    assigns =
      assign(assigns,
        card: card,
        production?: Cards.production?(card),
        wanted: wanted,
        id: assigns.within <> "object-" <> assigns.row.id,
        named?: wanted == nil or wanted == assigns.name,
        body: get_in(card, ["body", "text"]),
        fields: editor_fields(card)
      )

    ~H"""
    <.object_card id={@id} raised data-kind={@row.kind}>
      <:mark><.row_who who={@row.who} /></:mark>
      <:title><.object_title id={@id} row={@row} fold={@fold} /></:title>
      <:lamp>
        <.checked_age :if={@checked} id={@id} age={@checked} />
        <.project_tag :if={@project} id={@id <> "-project"} name={@project} />
        <.peer_place :if={@instance} id={@id} instance={@instance} thread={@thread} />
        <.lamp :if={@production?} kind="stuck" id={@id <> "-risk"}>Production</.lamp>
        <.lamp kind="turn">Your call</.lamp>
      </:lamp>
      <:body>
        <p class="text-meta text-graphite wrap-anywhere">
          {@card["label"]}<span :if={@card["reason"]}>. {@card["reason"]}</span>
        </p>
        <code
          :if={@body}
          class="block min-w-0 max-w-full overflow-x-auto rounded-md bg-well px-3 py-2.5 font-mono text-code whitespace-pre text-ink"
          phx-no-format
        >{@body}</code>
        <div
          :for={{field, i} <- Enum.with_index(@fields)}
          id={@id <> "-editor-#{i}"}
          class="grid gap-1"
        >
          <p class="text-caption font-semibold tracking-snug text-graphite">{field.label}</p>
          <p
            class="rounded-md bg-well px-3 py-2.5 text-body-sm whitespace-pre-wrap text-ink wrap-anywhere"
            phx-no-format
          >{field.value}</p>
        </div>
        <.consequences
          approve={"#{Attention.card_words(@card)} runs once on #{@wanted || @card["target_label"] || @card["target"]}."}
          deny="Nothing runs. The agent that asked reads that you said no."
        />
        <p :if={@production? and !@wanted} id={@id <> "-production"} class="text-meta text-ink-2">
          This writes to a production target.
        </p>
        <.remote_note id={@id <> "-note"} note={@note} />
        <p :if={@checked} class="text-caption text-graphite sm:hidden">
          {String.capitalize(@checked)}.
        </p>
      </:body>
      <:chat :if={@chat}><.card_chat id={@id} chat={@chat} class="-mx-4" /></:chat>
      <:field :if={@wanted}>
        <.short_name
          id={@id <> "-name"}
          row={@row.id}
          disabled={@down}
          short_name={@wanted}
          name={@name}
          approve={@id <> "-approve"}
          events_to={@events_to}
        />
      </:field>
      <:actions
        id={@id <> "-deny"}
        type="button"
        safe
        phx-click="att_deny"
        phx-target={@events_to}
        phx-value-row={@row.id}
        disabled={@down}
      >
        Deny
      </:actions>
      <:actions
        id={@id <> "-approve"}
        type="button"
        intent={:irreversible}
        phx-click="att_approve"
        phx-target={@events_to}
        phx-value-row={@row.id}
        disabled={@down or not @named?}
      >
        Approve
      </:actions>
    </.object_card>
    """
  end

  # The decisions a peer's object offers, in the order they draw: the
  # bordered ones first, the irreversible one last.
  @remote_buttons [
    {"deny", "Deny", :secondary},
    {"allow_session", "Allow for this session", :secondary},
    {"allow_once", "Allow once", :irreversible},
    {"thumbs_up", "Thumbs up", :irreversible},
    {"approve", "Approve", :irreversible},
    {"restart", "Restart its sessions", :tertiary},
    {"restore", "Restore", :recovery},
    {"settle", "Got it", :secondary},
    {"remove_flag", "Take my label off", :secondary},
    {"mark_handled", "Mark handled", :secondary}
  ]

  attr :id, :string, required: true
  attr :more, :string, default: nil, doc: "the list under the sentence, one thing a line"

  # A thread that says in its words alone that it waits (ontic.attention.left_waiting).
  defp left_waiting(assigns) do
    ~H"""
    <ul :if={@more} id={@id <> "-more"} class="list-disc pl-5 text-body-sm text-ink-2">
      <li :for={line <- String.split(@more, "\n", trim: true)} class="wrap-anywhere">{line}</li>
    </ul>
    <p class="text-meta text-graphite">It said so in its reply and opened no card.</p>
    """
  end

  # What stopped or waits there with no hold: its card here is the one its machine draws.
  @stopped ~w(stuck_session failed_routine paused_watch failed_command command_result
              errored_pr_watch failed_commitment pm_proposal eval_change)a

  @doc """
  A waiting item from another of the owner's machines
  (ontic.attention.federated_home, ontic.attention.remote_approvals), as
  that machine draws it: an ask, a hold, a cross-domain message, a
  draft's sign-off or an mcpd card goes to its own object, built from the
  detail the machine's snapshot sent, with the machine's `<.instance_tag>`
  in its tray. Its decisions go to that machine (`att_remote`, or the
  card's and the sign-off's own events, which Home sends there), with the
  digest of what it showed. Any other kind draws its tray and title with
  the decisions that machine takes. While its machine is out of reach
  (`down`), or a card or draft waits on that machine's mcpd, the buttons
  are off and a line says why. A kind that needs its detail but came
  without it offers only Deny.

  A row Home settles (ontic.attention.remote_home_actions) shows a
  ticket's ref after its title and opens only a page that shows it: Open
  ticket on its link, or Open on <machine> at its thread
  there, or for a card about the machine itself at the machine on
  /instances. What it asks about stands on the card: the sources Approve
  approves, a conflict's two sides with the choices this machine's own card
  has, what an agent changed. Beside it sit Mark handled, Got it (Keep the
  change on a change, Skip on a handover row), Restore or Restart its sessions
  when that machine takes them, and Confirm on a digest's routine facts. An object with no decision says where to take it, so none
  reads as a dead card.
  """
  attr :row, Row, required: true
  attr :name, :string, default: nil
  attr :down, :boolean, default: false
  attr :fold, :boolean, default: false, doc: "its title folds it back into its index row"
  attr :project, :string, default: nil

  attr :decision, :any, default: nil
  attr :events_to, :any, default: nil, doc: "the component its taps go to, the page by default"

  attr :within, :string,
    default: "",
    doc: "what its ids start with where the page may draw it too"

  attr :pinned, :boolean, default: false, doc: "a decision's choices stand outside the card"
  attr :keeps, :boolean, default: false, doc: "an answer waits here while its machine is away"
  attr :combine, :string, default: nil, doc: "a conflict's text while Combine is open"
  attr :detail, :map, default: %{}, doc: "a quota turn's logins (`ThreadLive.Home.detail/1`)"

  attr :chat, :map, default: nil, doc: "what card_chat/1 asks about"

  # Nothing on it can be done from here, so it is only read. The choices of a question stay in
  # sight, since they are part of what it asks.
  def remote_object(%{row: %Row{kind: kind, data: %{reads_only?: true} = data} = row} = assigns) do
    assigns =
      assign(assigns,
        choices?: kind in [:question, :decision_ask],
        row: %{row | data: %{data | reads_only?: :within}}
      )

    ~H"""
    <div class="o-reads-only contents" data-choices={@choices?}>{remote_object(assigns)}</div>
    """
  end

  # Their answer was not used, since the card was settled before it came.
  def remote_object(%{row: %Row{data: %{unsent?: true, hold: %Hold{} = hold}} = row} = assigns) do
    %{"why" => why, "said" => said} = hold.answer

    assigns =
      assign(remote_assigns(assigns),
        id: assigns.within <> "object-" <> row.id,
        title: hold.payload["topic"] || row.title,
        why: why,
        said: chose(said),
        note: if(said["own"] != true, do: said["note"]),
        pick: row.who[:pick]
      )

    ~H"""
    <section
      id={@id}
      data-pill={@title}
      class="max-w-(--o-layout-object) overflow-hidden rounded-obj border border-line-strong bg-raised shadow-raise"
    >
      <.tray id={@id <> "-tray"} pick={@pick} fold={@fold && @row.id} whole>
        <span class="wrap-anywhere">{@title}</span>
        <:lamp>
          <.peer_place id={@id} instance={@instance} thread={@row.data[:thread]} />
          <.lamp kind="turn" id={@id <> "-lamp"}>Not sent</.lamp>
        </:lamp>
      </.tray>
      <div class="grid grid-cols-1 gap-3 px-4 py-3.5">
        <p id={@id <> "-why"} class="text-body text-ink wrap-anywhere">{@why}</p>
        <div id={@id <> "-said"} class="grid gap-1 text-meta text-ink-2">
          <p class="wrap-anywhere">{@said}</p>
          <p :if={@note} class="whitespace-pre-line wrap-anywhere">{@note}</p>
        </div>
        <div class="flex justify-end">
          <.button
            id={@id <> "-seen"}
            type="button"
            phx-click="shell_answer_seen"
            phx-value-row={@row.id}
            class="max-desk:w-full"
          >
            Got it
          </.button>
        </div>
      </div>
    </section>
    """
  end

  def remote_object(%{row: %Row{kind: :ask, data: %{hold: %Hold{}}}} = assigns) do
    assigns = remote_assigns(assigns)

    ~H"""
    <.ask_object
      chat={@chat}
      hold={@row.data.hold}
      raises?={"raise_limit" in Remote.offered(@row)}
      who={@row.who[:name] || "An agent"}
      pick={@row.who[:pick]}
      prefix={@prefix}
      down={@off?}
      remote={@row.id}
      instance={@instance}
      thread={@row.data[:thread]}
      project={@project}
      note={@note}
      events_to={@events_to}
      fold={@fold && @row.id}
      snooze={SnoozeMenu.token(@row)}
    />
    """
  end

  def remote_object(%{row: %Row{kind: :cross_domain, data: %{hold: %Hold{}}}} = assigns) do
    assigns = remote_assigns(assigns)

    ~H"""
    <.cross_domain_object
      chat={@chat}
      hold={@row.data.hold}
      session?={"allow_session" in Remote.offered(@row)}
      pick={@row.who[:pick]}
      prefix={@prefix}
      down={@off?}
      remote={@row.id}
      instance={@instance}
      thread={@row.data[:thread]}
      project={@project}
      note={@note}
      events_to={@events_to}
      fold={@fold && @row.id}
      snooze={SnoozeMenu.token(@row)}
    />
    """
  end

  def remote_object(%{row: %Row{kind: kind, data: %{hold: %Hold{}}}} = assigns)
      when kind in [:tool_hold, :field_change] do
    assigns = remote_assigns(assigns)

    ~H"""
    <.hold_object
      chat={@chat}
      hold={@row.data.hold}
      who={@row.who[:name] || "An agent"}
      pick={@row.who[:pick]}
      prefix={@prefix}
      down={@off?}
      remote={@row.id}
      instance={@instance}
      thread={@row.data[:thread]}
      project={@project}
      note={@note}
      events_to={@events_to}
      fold={@fold && @row.id}
      snooze={SnoozeMenu.token(@row)}
    />
    """
  end

  def remote_object(%{row: %Row{kind: :question, data: %{hold: %Hold{}}}} = assigns) do
    assigns = remote_assigns(assigns)

    ~H"""
    <.question_object
      chat={@chat}
      away={@away?}
      hold={@row.data.hold}
      who={@row.who[:name] || "An agent"}
      pick={@row.who[:pick]}
      prefix={@prefix}
      down={@off?}
      remote={@row.id}
      instance={@instance}
      thread={@row.data[:thread]}
      project={@project}
      note={@note}
      events_to={@events_to}
      fold={@fold && @row.id}
      snooze={if(!@away?, do: SnoozeMenu.token(@row))}
    />
    """
  end

  def remote_object(%{row: %Row{kind: :decision_ask, data: %{hold: %Hold{}}}} = assigns) do
    assigns = remote_assigns(assigns)

    ~H"""
    <.decision_ask_object
      chat={@chat}
      away={@away?}
      pinned={@pinned}
      takes_words={@row.data[:own_words?] == true}
      hold={@row.data.hold}
      who={@row.who[:name] || "An agent"}
      pick={@row.who[:pick]}
      prefix={@prefix}
      down={@off?}
      remote={@row.id}
      instance={@instance}
      thread={@row.data[:thread]}
      project={@project}
      note={@note}
      events_to={@events_to}
      fold={@fold && @row.id}
      snooze={if(!@away?, do: SnoozeMenu.token(@row))}
    />
    """
  end

  def remote_object(%{row: %Row{kind: :routine_proposal, data: %{hold: %Hold{}}}} = assigns) do
    assigns = remote_assigns(assigns)

    ~H"""
    <.routine_proposal_object
      chat={@chat}
      hold={@row.data.hold}
      who={@row.who[:name] || "An agent"}
      pick={@row.who[:pick]}
      prefix={@prefix}
      down={@off?}
      remote={@row.id}
      instance={@instance}
      thread={@row.data[:thread]}
      project={@project}
      note={@note}
      events_to={@events_to}
      fold={@fold && @row.id}
      snooze={SnoozeMenu.token(@row)}
    />
    """
  end

  def remote_object(%{row: %Row{kind: :draft, data: %{signoff: %{}}}} = assigns) do
    assigns = remote_assigns(assigns)

    ~H"""
    <.signoff_object
      chat={@chat}
      id={@within <> "object-" <> @row.id}
      view={@row.data.signoff}
      who={@row.who[:name] || "An agent"}
      pick={@row.who[:pick]}
      disabled={@off?}
      no_approve={@no_approve?}
      remote={@row.id}
      there={{@row.data.instance, @row.data.remote_id}}
      instance={@instance}
      thread={@row.data[:thread]}
      project={@project}
      note={@note}
      events_to={@events_to}
      fold={@fold && @row.id}
      snooze={SnoozeMenu.token(@row)}
    />
    """
  end

  def remote_object(%{row: %Row{kind: :card, data: %{card: %{}}}} = assigns) do
    assigns = remote_assigns(assigns)

    ~H"""
    <.card_object
      chat={@chat}
      row={@row}
      card={@row.data.card}
      within={@within}
      name={@name}
      down={@off?}
      instance={@instance}
      thread={@row.data[:thread]}
      project={@project}
      note={@note}
      events_to={@events_to}
      fold={@fold}
    />
    """
  end

  def remote_object(%{row: %Row{kind: :conflict, data: %{meta: %{conflict: _}}}} = assigns) do
    assigns = remote_assigns(assigns)

    assigns =
      assign(assigns,
        id: assigns.within <> "object-" <> assigns.row.id,
        conflict: assigns.row.data.meta.conflict,
        project_label: assigns.project || assigns.row.data.meta[:project_slug],
        off?: assigns.off? or Remote.offered(assigns.row) == []
      )

    ~H"""
    <.object_card wide_lamp id={@id} raised={not @off?} data-kind={@row.kind}>
      <:mark><.row_who who={@row.who} /></:mark>
      <:title><.object_title id={@id} row={@row} fold={@fold} /></:title>
      <:lamp>
        <.project_tag :if={@project_label} id={@id <> "-project"} name={@project_label} />
        <.peer_place id={@id} instance={@instance} thread={@row.data[:thread]} />
        <.lamp kind="turn" variant={:text}>Conflict</.lamp>
      </:lamp>
      <:body>
        <.conflict_sides
          id={@id}
          conflict={@conflict}
          combine={@combine}
          values={[row: @row.id]}
          down={@off?}
        />
        <.remote_note id={@id <> "-note"} note={@note} />
      </:body>
      <:chat :if={@chat}><.card_chat id={@id} chat={@chat} class="-mx-4" /></:chat>
      <:actions
        :if={@combine}
        id={@id <> "-combine-cancel"}
        type="button"
        intent={:tertiary}
        phx-click="att_combine_cancel"
        phx-value-row={@row.id}
      >
        Cancel
      </:actions>
      <:actions
        :if={@combine}
        id={@id <> "-combine-save"}
        type="submit"
        form={@id <> "-combine-form"}
        disabled={@off?}
      >
        Save {@conflict.label}
      </:actions>
      <:actions
        :if={!@combine && @conflict.draft}
        id={@id <> "-combine"}
        type="button"
        phx-click="att_combine"
        phx-value-row={@row.id}
        disabled={@off?}
      >
        <.icon name="hero-arrows-pointing-in-mini" class="size-4" /> Combine
      </:actions>
      <:actions
        :if={!@combine}
        id={@id <> "-keep-both"}
        type="button"
        intent={if @conflict.draft, do: :tertiary, else: :secondary}
        phx-click="att_keep"
        phx-value-row={@row.id}
        phx-value-keep="both"
        disabled={@off?}
      >
        Keep both
      </:actions>
    </.object_card>
    """
  end

  def remote_object(%{row: %Row{kind: :quota} = row} = assigns) do
    assigns = remote_assigns(assigns)

    assigns =
      assign(assigns,
        id: assigns.within <> "object-" <> row.id,
        session: row.data[:ended],
        thread: row.data[:thread],
        mark?: "mark_handled" in Remote.offered(row),
        # A machine out of reach was not asked, so nothing is being checked.
        retry: assigns.detail[:retry] || if(assigns.down, do: :unknown),
        path:
          if(slug = row.data.meta[:chat_slug],
            do: Remote.thread_path(row.data.instance, slug),
            else: row.data[:thread][:path]
          )
      )

    acts? = assigns.mark? or match?(%{allowed: [_ | _]}, assigns.retry)
    assigns = assign(assigns, note: assigns.note || if(not acts?, do: blind_note(row)))

    ~H"""
    <.quota_card
      id={@id}
      row={@row}
      fold={@fold}
      session={@session}
      retry={@retry}
      path={@path}
      off?={@off?}
      events_to={@events_to}
      instance={@instance}
      thread={@thread}
      project={@project}
      note={@note}
      mark?={@mark?}
    />
    """
  end

  # A card with no hold, as its own machine draws it. Ask Operator on it asks the Operator
  # there, who can read the records.
  def remote_object(%{row: %Row{kind: kind}} = assigns) when kind in @stopped do
    %{row: row} = assigns
    decisions = Remote.offered(row)
    assigns = remote_assigns(assigns)

    assigns =
      assign(assigns,
        id: assigns.within <> "object-" <> row.id,
        thread: row.data[:thread],
        blind?: row.data.blind?,
        lamp: stopped_lamp(row),
        note: assigns.note || if(row.data.blind?, do: blind_note(row)),
        raised?: decisions != [] and not assigns.off?,
        failure: if(not row.data.blind?, do: linked_failure(row)),
        buttons:
          for(
            {key, _, _, to} = b <- stopped_buttons(row),
            to != nil or key in ["start" | decisions],
            do: b
          )
      )

    ~H"""
    <.object_card id={@id} raised={@raised?} data-kind={@row.kind}>
      <:mark><.row_who who={@row.who} /></:mark>
      <:title><.object_title id={@id} row={@row} fold={@fold} /></:title>
      <:lamp>
        <.project_tag :if={@project} id={@id <> "-project"} name={@project} />
        <.peer_place id={@id} instance={@instance} thread={@thread} />
        <.lamp kind={elem(@lamp, 0)}>{elem(@lamp, 1)}</.lamp>
      </:lamp>
      <:body>
        <.stopped_body :if={not @blind?} id={@id} kind={@row.kind} data={@row.data} />
        <.diagnose
          :if={@failure}
          id={@id <> "-diagnose"}
          failure={@failure}
          class="justify-self-start"
        />
        <.remote_note id={@id <> "-note"} note={@note} />
      </:body>
      <:chat :if={@chat}><.card_chat id={@id} chat={@chat} class="-mx-4" /></:chat>
      <:actions
        :for={{key, label, intent, to} <- @buttons}
        id={@id <> "-" <> key}
        intent={intent}
        {stopped_tap(key, to, @row.id, @events_to, @off?)}
      >
        {label}
      </:actions>
    </.object_card>
    """
  end

  def remote_object(assigns) do
    %{row: row} = assigns
    decisions = Remote.offered(row)
    meta = Map.get(row.data, :meta, %{})
    assigns = remote_assigns(assigns)

    buttons =
      for {d, label, intent} <- @remote_buttons,
          d in decisions,
          do: remote_button({d, label, intent}, row.kind, meta)

    handover = if not assigns.off?, do: handover_open(row, meta)

    assigns =
      assign(assigns,
        id: assigns.within <> "object-" <> row.id,
        meta: meta,
        project_label: assigns.project || meta[:project_slug],
        thread: row.data[:thread],
        note: assigns.note || if(decisions == [] and !meta[:in_thread?], do: blind_note(row)),
        where: if(!handover, do: handover_place(row, decisions)),
        buttons: buttons,
        opens: handover || remote_open(row, meta, buttons != [] and not assigns.off?)
      )

    ~H"""
    <.object_card wide_lamp id={@id} raised={@buttons != [] and not @off?} data-kind={@row.kind}>
      <:mark><.row_who who={@row.who} /></:mark>
      <:title>
        <.object_title
          id={@id}
          row={without_sources(@row, @meta[:sources])}
          fold={@fold}
          ref={@meta[:ref]}
        />
      </:title>
      <:lamp>
        <.project_tag :if={@project_label} id={@id <> "-project"} name={@project_label} />
        <.peer_place id={@id} instance={@instance} thread={@thread} />
        <.lamp :if={not @off?} kind="turn">Your call</.lamp>
      </:lamp>
      <:body>
        <p
          :if={@meta[:path]}
          id={@id <> "-path"}
          class="font-mono text-code wrap-anywhere text-graphite"
        >
          {@meta.path}
        </p>
        <p
          :if={(@row.kind == :bw and @meta[:board]) && !@meta[:link]}
          id={@id <> "-board"}
          class="text-meta wrap-anywhere text-graphite"
        >
          {@meta.board}
        </p>
        <.left_waiting :if={@meta[:waits?]} id={@id} more={@meta[:more]} />
        <.proposed_sources :if={@meta[:sources]} id={@id} sources={@meta.sources} />
        <.change_lines :if={@meta[:changes]} id={@id <> "-changes"} changes={@meta.changes} />
        <p :if={@where} id={@id <> "-where"} class="text-body-sm text-ink-2">{@where}</p>
        <UpdateComponents.changed_files
          :if={@row.kind == :update_approval and @row.data[:update]}
          id={@id <> "-files"}
          waiting={@row.data.update.waiting}
        />
        <UpdateComponents.failed_update
          :if={@row.kind == :update_failed and @row.data[:update]}
          id={@id}
          update={@row.data.update}
          machine={@instance}
        />
        <p :if={@row.data[:note]} id={@id <> "-reason"} class="text-meta text-graphite">
          {@row.data.note}
        </p>
        <p :if={@meta[:routine]} class="text-meta text-graphite">
          Thumbs up clears this digest but confirms none of its facts.
        </p>
        <.remote_note id={@id <> "-note"} note={@note} />
      </:body>
      <:field :if={@meta[:routine]}>
        <.routine_confirm
          id={@id <> "-routine"}
          row={@row.id}
          n={@meta.routine.n}
          held={@meta.routine.held}
          down={@off?}
          events_to={@events_to}
          remote?
        />
      </:field>
      <:chat :if={@chat}><.card_chat id={@id} chat={@chat} class="-mx-4" /></:chat>
      <:actions
        :if={@opens && @opens.external?}
        id={@id <> "-open"}
        href={@opens.to}
        target="_blank"
        rel="noopener noreferrer"
      >
        {@opens.label}
        <.icon name="hero-arrow-top-right-on-square-mini" class="size-4" />
      </:actions>
      <:actions
        :if={@opens && !@opens.external?}
        id={@id <> "-open"}
        intent={@opens[:intent] || :secondary}
        navigate={@opens.to}
      >
        {@opens.label}
      </:actions>
      <:actions
        :for={{decision, label, intent} <- @buttons}
        id={@id <> "-" <> decision}
        type="button"
        intent={intent}
        safe={decision in ~w(deny allow_session)}
        phx-click="att_remote"
        phx-target={@events_to}
        phx-value-row={@row.id}
        phx-value-decision={decision}
        disabled={@off?}
      >
        <.icon :if={decision == "thumbs_up"} name="hero-hand-thumb-up-mini" class="size-4" />
        <.icon :if={decision == "restore"} name="hero-arrow-uturn-left-mini" class="size-4" />
        {label}
      </:actions>
    </.object_card>
    """
  end

  defp stopped_lamp(%Row{kind: :paused_watch, data: %{watch: %{held: :budget}}}),
    do: {"turn", "Held"}

  defp stopped_lamp(%Row{kind: :paused_watch}), do: {"turn", "Paused"}
  defp stopped_lamp(%Row{kind: :failed_command}), do: {"stuck", "Failing"}
  defp stopped_lamp(%Row{kind: :command_result}), do: {"turn", "Result"}
  defp stopped_lamp(%Row{kind: :pm_proposal}), do: {"turn", "Proposal"}
  defp stopped_lamp(%Row{kind: :eval_change}), do: {"turn", "Your call"}
  defp stopped_lamp(_row), do: {"stuck", Presence.word(:stuck)}

  # Its buttons in the order its machine has them: a decision, or a link with where it goes.
  defp stopped_buttons(%Row{kind: kind, data: data}) do
    thread = data[:thread][:path]
    schedules = {"schedules", "Open schedules", :tertiary, "/schedules"}

    case kind do
      :stuck_session ->
        start? = Remote.startable?(data)

        if(start?, do: [{"start", "Start it again", :secondary, nil}], else: []) ++
          [
            {"open", "Open thread", if(start?, do: :tertiary, else: :secondary), thread},
            {"mark_handled", "Dismiss", :tertiary, nil}
          ]

      :failed_routine ->
        [{"run", "Run now", :secondary, nil}, {"dismiss", "Dismiss", :tertiary, nil}, schedules]

      :paused_watch ->
        [
          {"keep_watch", "Keep timer", :secondary, nil},
          {"stop_watch", "Stop timer", :tertiary, nil},
          {"open", "Open thread", :tertiary, thread}
        ]

      :failed_command ->
        [
          {"run", "Run now", :secondary, nil},
          {"send_again", "Send again", :tertiary, nil},
          {"dismiss", "Dismiss", :tertiary, nil},
          command_page(data, data[:run], "Open the log") || schedules
        ]

      :command_result ->
        [
          {"send_again", "Send again", :secondary, nil},
          {"dismiss", "Dismiss", :tertiary, nil},
          command_page(data, data[:said], "Open run") || schedules
        ]

      :errored_pr_watch ->
        [
          {"prs", "Open in Pull requests", :secondary, "/prs?instance=" <> data.instance},
          {"open", "Open thread", :tertiary, thread},
          {"pr", "Open pull request", :tertiary, data[:link]},
          {"stop_watch", "Stop watching", :tertiary, nil}
        ]

      :failed_commitment ->
        [
          {"retry", "Retry", :secondary, nil},
          {"dismiss", "Dismiss", :tertiary, nil},
          {"open", "Open thread", :tertiary, thread}
        ]

      :pm_proposal ->
        [{"approve", "Accept", :secondary, nil}, {"dismiss", "Dismiss", :tertiary, nil}]

      :eval_change ->
        next = if data[:waiting], do: data.waiting.version + 1
        [{"save", "Save as v#{next}", :primary, nil}, {"skip", "Skip", :secondary, nil}]
    end
  end

  # An older Ontic there does not name the routine.
  defp command_page(%{instance: name, routine: %{id: id}}, run, label) when is_binary(id) do
    label = if run, do: label, else: "Open routine"
    {"log", label, :tertiary, Remote.command_path(name, id, run && run.id)}
  end

  defp command_page(_data, _run, _label), do: nil

  defp stopped_tap(_key, "https://" <> _ = to, _row, _events_to, _off?),
    do: %{href: to, target: "_blank", rel: "noopener noreferrer"}

  defp stopped_tap(_key, "/" <> _ = to, _row, _events_to, _off?), do: %{navigate: to}

  # The thread's own Retry there, so it is no decision about the row.
  defp stopped_tap("start", nil, row, events_to, off?) do
    %{
      "type" => "button",
      "phx-click" => "att_retry",
      "phx-target" => events_to,
      "phx-value-row" => row,
      "disabled" => off?
    }
  end

  defp stopped_tap(decision, nil, row, events_to, off?) do
    %{
      "type" => "button",
      "phx-click" => "att_remote",
      "phx-target" => events_to,
      "phx-value-row" => row,
      "phx-value-decision" => decision,
      "disabled" => off?
    }
  end

  attr :id, :string, required: true
  attr :kind, :atom, required: true
  attr :data, :map, required: true

  defp stopped_body(%{kind: :paused_watch} = assigns) do
    ~H"""
    <p class="text-body-sm text-ink-2">
      {OnticWeb.Components.ScheduleComponents.watch_when(@data.watch)}
    </p>
    <p :if={@data.watch.stop_condition} class="text-meta text-graphite wrap-anywhere">
      Until {@data.watch.stop_condition}.
    </p>
    """
  end

  defp stopped_body(%{kind: :failed_command} = assigns) do
    ~H"""
    <.linked_error id={@id <> "-error"} text={failing_words(@data.routine, @data.run)} />
    <.last_line :if={@data.run && @data.run.last_line} id={@id <> "-line"} text={@data.run.last_line} />
    <.exact_words :if={@data.said && @data.said.result} id={@id <> "-text"} text={@data.said.result} />
    <.not_told id={@id} run={@data.said} reader={@data[:reader]} />
    """
  end

  defp stopped_body(%{kind: :command_result} = assigns) do
    {headline, text} = Commands.split(assigns.data.said.result)
    assigns = assign(assigns, headline: headline, text: text, run: assigns.data.said)

    ~H"""
    <.result_lines id={@id} name={@data.routine.name} run={@run} headline={@headline} text={@text} />
    <.not_told id={@id} run={@run} reader={@data[:reader]} />
    """
  end

  defp stopped_body(%{kind: :pm_proposal} = assigns) do
    ~H"""
    <.proposal_lines id={@id} proposal={@data.proposal} />
    """
  end

  defp stopped_body(%{kind: :eval_change} = assigns) do
    ~H"""
    <OnticWeb.SweepComponents.counts
      id={@id}
      w={@data.waiting}
      base={OnticWeb.LinkedEvals.way(@data[:instance])}
    />
    """
  end

  defp stopped_body(assigns) do
    ~H"""
    <.linked_error id={@id <> "-error"} text={@data[:error] || "It gave no reason."} />
    """
  end

  # What failed there, as the card of that machine tells its own Operator.
  defp linked_failure(%Row{kind: kind, data: data} = row)
       when kind in ~w(stuck_session failed_routine failed_command failed_commitment
                       errored_pr_watch)a do
    if Ontic.Operator.asked_from_here?(data.instance) do
      {what, modules} =
        case kind do
          :stuck_session -> {"Session for", ["Ontic.Runtime.Session", "Ontic.Runtime"]}
          :failed_routine -> {"Sending routine", ["Ontic.Jobs.ScheduleTick", "Ontic.Schedules"]}
          :failed_command -> {"Command routine", ["Ontic.CommandRoutines"]}
          :failed_commitment -> {"Delivering commitment", ["Ontic.Workers.Commitment"]}
          :errored_pr_watch -> {"Polling pull request", ["Ontic.PrWatcher.Poller"]}
        end

      %{
        what: "#{what} #{row.title}",
        error: data[:error] || (data[:routine] && failing_words(data.routine, data.run)),
        at: row.at,
        records: [
          {"item", data.remote_id},
          {"session", data.session_id},
          {"thread", data[:thread][:slug]}
        ],
        modules: modules,
        page: "/",
        there: data.instance
      }
    end
  end

  defp linked_failure(_row), do: nil

  attr :id, :string, required: true
  attr :text, :string, required: true

  defp linked_error(assigns) do
    ~H"""
    <p id={@id} class="flex items-start gap-1.5 text-body-sm text-stuck-ink">
      <.icon name="hero-exclamation-circle-mini" class="mt-0.5 size-4 shrink-0" />
      <span class="min-w-0 wrap-anywhere">{@text}</span>
    </p>
    """
  end

  attr :id, :string, required: true
  attr :run, Run, default: nil
  attr :reader, :string, default: nil, doc: "whom it did not reach, or nil from an older release"

  defp not_told(assigns) do
    ~H"""
    <p
      :if={told = @run && undelivered(@run, @reader)}
      id={@id <> "-told"}
      class="text-meta text-graphite"
    >
      {told}
    </p>
    """
  end

  attr :id, :string, required: true
  attr :text, :string, required: true

  defp last_line(assigns) do
    ~H"""
    <code
      id={@id}
      class="min-w-0 rounded-md bg-well px-3 py-2 font-mono text-code whitespace-pre-wrap text-ink-2 wrap-anywhere"
      phx-no-format
    >{@text}</code>
    """
  end

  attr :id, :string, required: true
  attr :name, :string, required: true
  attr :run, Run, required: true
  attr :headline, :string, default: nil
  attr :text, :string, required: true

  defp result_lines(assigns) do
    ~H"""
    <p id={@id <> "-from"} class="text-meta text-graphite wrap-anywhere">
      {if @headline, do: @name <> " · "}{Stamp.stamp(@run.finished_at)}
    </p>
    <p :if={!@headline && @run.reason} class="text-body-sm text-ink wrap-anywhere">
      {ended_words(@run)}
    </p>
    <p :if={@run.tell_note} class="text-body-sm text-ink wrap-anywhere">{@run.tell_note}</p>
    <.exact_words :if={@text != ""} id={@id <> "-text"} text={@text} />
    """
  end

  attr :id, :string, required: true
  attr :proposal, :map, required: true

  defp proposal_lines(assigns) do
    ~H"""
    <p :if={@proposal.title} class="text-body-sm text-ink wrap-anywhere">{@proposal.title}</p>
    <.agent_words
      :if={@proposal.outcome}
      id={@id <> "-outcome"}
      text={@proposal.outcome}
      class="text-body-sm text-ink-2"
    />
    """
  end

  # An older release sends some kinds bare and takes no answer to them.
  defp blind_note(%Row{kind: kind, data: %{instance: instance}})
       when kind in [:decision_ask, :routine_proposal],
       do: "Answer this on #{instance}. Update Ontic there to answer it from here."

  defp blind_note(%Row{data: %{instance: instance}}), do: "Decide this on #{instance}."

  # Settling a change keeps it and a handover row skips it; settling anything
  # else only says they read it.
  defp remote_button({"settle", _label, intent}, :agent_changed, _meta),
    do: {"settle", "Keep the change", intent}

  defp remote_button({"restore", label, _intent}, :agent_changed, _meta),
    do: {"restore", label, :tertiary}

  defp remote_button({"settle", _label, intent}, kind, _meta) when kind in [:handover, :proposal],
    do: {"settle", "Skip", intent}

  defp remote_button({"approve", _label, _intent}, :proposal, meta),
    do: {"approve", proposal_button(%{meta[:adds] => true}), :reversible}

  defp remote_button({"settle", _label, _intent}, :note, %{waits?: true}),
    do: {"settle", "Nothing waits", :tertiary}

  defp remote_button(button, _kind, _meta), do: button

  # The questions, the archive and the grading are done from here, on the page of the linked
  # project, and the digest is read there.
  defp handover_open(%Row{kind: :handover, group: group, data: data}, meta)
       when group in [:write, :import, :grade] do
    step = %{write: "questions", import: "archive", grade: "acceptance"}[group]

    with to when is_binary(to) <- Remote.handover_path(data.instance, meta[:project_slug], step),
         do: %{label: step_words(group), to: to, external?: false}
  end

  defp handover_open(%Row{kind: :digest, data: data}, meta) do
    with to when is_binary(to) <-
           Remote.handover_path(data.instance, meta[:project_slug], "digest"),
         do: %{label: "Open the digest", to: to, external?: false, intent: :tertiary}
  end

  defp handover_open(_row, _meta), do: nil

  # What a handover step still needs, and where, when it cannot be done from here: a machine
  # out of reach and one with an older Ontic.
  defp handover_place(%Row{kind: :handover, group: group, data: data}, decisions) do
    if "approve" not in decisions,
      do: "#{step_words(group)} on this project's Handover tab on #{data.instance}."
  end

  defp handover_place(_row, _decisions), do: nil

  defp step_words(:write), do: "Write them"
  defp step_words(:import), do: "Import it"
  defp step_words(:grade), do: "Grade it"
  defp step_words(_decide), do: "Approve them"

  # The title of a card that lists the sources leaves the list out.
  defp without_sources(row, nil), do: row

  defp without_sources(row, sources) do
    list = Enum.map_join(sources, "; ", &Ontic.Sources.List.line/1)
    %{row | title: String.replace_suffix(row.title, ": " <> list <> ".", "")}
  end

  attr :id, :string, required: true
  attr :sources, :list, required: true

  defp proposed_sources(assigns) do
    ~H"""
    <HandoverComponents.source_lines within={@id <> "-"} sources={@sources} />
    <p class="text-meta text-graphite">
      The backfill starts once you approve this list and your questions are saved.
    </p>
    """
  end

  # What an agent changed, a field at a time.
  attr :id, :string, required: true
  attr :changes, :list, required: true

  defp change_lines(assigns) do
    ~H"""
    <dl id={@id} class="grid gap-3">
      <div :for={change <- @changes} class="grid gap-1">
        <dt class="text-meta font-semibold text-graphite">{change.label}</dt>
        <dd
          :for={{word, text} <- [{"Was", or_nothing(change.from)}, {"Now", or_nothing(change.to)}]}
          class="flex gap-2 text-body-sm text-ink"
        >
          <span class="shrink-0 text-graphite">{word}</span>
          <span class="min-w-0 whitespace-pre-line wrap-anywhere" phx-no-format>{text}</span>
        </dd>
      </div>
    </dl>
    """
  end

  defp or_nothing(""), do: "Nothing"
  defp or_nothing(text), do: text

  # Where a peer's row opens: a page that shows it, or none. A ticket opens
  # on its link, a question in its thread, a change or a note in its agent's thread, and only a
  # card about the machine itself on /instances. The project page of another
  # machine shows none of these, so no row opens it. A row whose decisions it
  # can take now needs no other link.
  defp remote_open(%Row{kind: kind, data: %{instance: instance}} = row, meta, acts?) do
    on = "Open on " <> instance
    thread = row.data[:thread]

    cond do
      kind == :bw and meta[:link] ->
        %{label: "Open ticket", to: meta.link, external?: true}

      kind == :question and meta[:chat_slug] ->
        %{label: on, to: Remote.thread_path(instance, meta.chat_slug), external?: false}

      meta[:in_thread?] && thread[:path] ->
        %{label: "Open thread", to: thread.path, external?: false}

      (kind == :note and meta[:waits?]) && thread[:path] ->
        %{label: "Open thread", to: thread.path, external?: false}

      kind in [:agent_changed, :note] ->
        if thread[:name],
          do: %{label: "Open thread", to: thread.path, external?: false, intent: :tertiary}

      kind in [:update_approval, :update_failed] ->
        %{label: on, to: Remote.thread_path(instance), external?: false}

      not acts? and thread[:path] != nil ->
        %{label: on, to: thread.path, external?: false}

      true ->
        nil
    end
  end

  # What every peer's object reads: its machine, the prefix that makes its
  # ids "object-<row id>", whether its buttons are off and the line that
  # says why. A card needs that machine's mcpd, and so does a draft's Approve.
  defp remote_assigns(%{row: %Row{kind: kind, data: data}, down: down} = assigns) do
    mcpd_off? = kind in [:card, :draft] and not data.mcpd?
    no_approve? = mcpd_off? and is_map(data[:signoff])
    # Its machine is away, and an answer waits here for it.
    away? = assigns[:keeps] == true and data.down and KeptAnswers.keeps?(assigns.row)
    down = down and not away?

    assign(assigns,
      instance: data.instance,
      away?: away?,
      prefix: assigns.within <> "object-peer-" <> data.instance <> "--",
      no_approve?: no_approve?,
      off?:
        down or data[:reads_only?] == :within or (mcpd_off? and not no_approve?) or
          assigns.decision in [:sending, :settled],
      note:
        cond do
          assigns.decision == :sending ->
            "Sending to #{data.instance}"

          assigns.decision == :settled ->
            "Settled on #{data.instance}."

          data[:reads_only?] ->
            "#{data.instance} only connects to this machine. Decide this there."

          is_binary(assigns.decision) ->
            assigns.decision

          away? ->
            "#{data.instance} is out of reach. Your answer goes out when it is back."

          down ->
            "You can act on this once #{data.instance} answers."

          no_approve? ->
            "mcpd on #{data.instance} is not connected. Approve waits until it is back."

          mcpd_off? ->
            "mcpd on #{data.instance} is not connected. This waits until it is back."

          true ->
            nil
        end
    )
  end

  # An object's tray: who it comes from, a title that wraps to two lines
  # because it names something the owner acts on, and its lamps, under the
  # title below 760 px and beside it from there.
  attr :id, :string, default: nil, doc: "the title's id"
  attr :pick, :map, default: nil
  attr :fold, :string, default: nil, doc: "the index row the title folds the object back into"
  attr :toggle, :string, default: nil, doc: "the fold toggle's id"
  attr :card, :string, default: nil, doc: "the id of the card it heads"
  attr :hold, Hold, default: nil
  attr :snooze, :any, default: nil, doc: "true, or what names a peer's hold to the snooze menu"
  attr :whole, :boolean, default: false, doc: "its title is part of what they say yes to"
  slot :inner_block, required: true
  slot :lamp

  defp tray(assigns) do
    ~H"""
    <header class={[
      "flex items-start gap-2 border-b border-line bg-tray px-4 py-2.5 desk:items-center",
      @fold && "max-desk:pr-12"
    ]}>
      <.agent_mark :if={@pick} mark={@pick} size={20} />
      <div class={tray_stack_class()}>
        <button
          :if={@fold}
          id={@toggle}
          type="button"
          phx-click="att_toggle"
          phx-value-row={@fold}
          aria-expanded="true"
          data-row-toggle
          class="group flex min-w-0 cursor-pointer items-start gap-1.5 text-left max-desk:-my-2.5 max-desk:py-2.5 desk:grow desk:basis-60 desk:items-center"
        >
          <b
            id={@id}
            class={[
              "min-w-0 break-words wrap-anywhere text-body font-semibold",
              !@whole && "line-clamp-2"
            ]}
          >
            {render_slot(@inner_block)}
          </b>
          <.icon
            name="hero-chevron-up-micro"
            class="mt-0.5 size-3.5 shrink-0 text-icon group-hover:text-ink desk:mt-0"
          />
        </button>
        <b
          :if={!@fold}
          id={@id}
          data-fold-title={@hold && folds?(@card)}
          class={[
            "min-w-0 break-words wrap-anywhere text-body font-semibold data-fold-title:cursor-pointer desk:grow desk:basis-60",
            if(@whole, do: "in-data-folded:line-clamp-2", else: "line-clamp-2")
          ]}
        >
          {render_slot(@inner_block)}
        </b>
        <span class="flex max-w-full flex-wrap items-center gap-2 desk:flex-nowrap">
          {render_slot(@lamp)}
        </span>
      </div>
      <.card_tools :if={@hold} id={@card} hold={@hold} snooze={@snooze} folds={!@fold} />
    </header>
    """
  end

  # What ends a card's head: Snooze, and in a thread the chevron that folds the card
  # to its head (ontic.web.shell.req.snooze_waiting). A folded card still waits.
  attr :id, :string, required: true
  attr :hold, Hold, required: true
  attr :snooze, :any, default: true
  attr :folds, :boolean, default: false

  defp card_tools(assigns) do
    %{id: id, hold: hold, snooze: snooze} = assigns
    token = if snooze == true, do: SnoozeMenu.token(hold), else: snooze

    assigns =
      assign(assigns,
        snoozed?: Hold.snoozed?(hold),
        token: token,
        folds: assigns.folds and folds?(id)
      )

    ~H"""
    <span
      :if={Hold.current(@hold).status == :pending and not Hold.answered?(@hold)}
      class="-my-1 -mr-2 flex shrink-0 items-center gap-1"
    >
      <SnoozeMenu.bring_back
        :if={@snoozed? and @token != nil}
        id={@id <> "-back"}
        names={@token}
        name={@hold.ref}
        size="xs"
      />
      <SnoozeMenu.snooze_button
        :if={!@snoozed? and @token != nil}
        id={@id <> "-snooze"}
        tokens={[@token]}
      />
      <.icon_button
        :if={@folds}
        id={@id <> "-fold"}
        icon="hero-chevron-up-mini"
        label="Fold"
        size="sm"
        phx-hook=".CardFold"
        data-snoozed={@snoozed?}
        aria-controls={@id}
        class={["aria-[expanded=false]:rotate-180", @snoozed? && "max-desk:hidden"]}
      />
    </span>
    <script :type={Phoenix.LiveView.ColocatedHook} name=".CardFold">
      // The folded cards, by id, on this device. A snoozed card starts folded, and
      // opening it to read it is not kept.
      const KEY = "ontic:cards-folded"
      const KEPT = 200
      const read = () => {
        try { return JSON.parse(localStorage.getItem(KEY)) || [] } catch (_e) { return [] }
      }

      export default {
        mounted() {
          this.tap = event => {
            if (event.target.closest("button") !== this.el && !event.target.closest("[data-fold-title]")) return
            const folded = !this.card.hasAttribute("data-folded")
            if (!this.snoozed) {
              const others = read().filter(id => id !== this.card.id)
              const kept = folded ? [...others, this.card.id].slice(-KEPT) : others
              try { localStorage.setItem(KEY, JSON.stringify(kept)) } catch (_e) {}
            }
            this.fold(folded)
          }
          this.bind()
          this.start()
        },
        updated() {
          this.bind()
          if (this.snoozed !== this.el.hasAttribute("data-snoozed")) this.start()
        },
        // An answer takes the button away, and what was decided stays in sight.
        destroyed() {
          this.head.removeEventListener("click", this.tap)
          if (this.card?.isConnected) this.js().removeAttribute(this.card, "data-folded")
        },
        // A patch can put the button into a new head.
        bind() {
          this.card = document.getElementById(this.el.getAttribute("aria-controls"))
          const head = this.el.closest("header")
          if (head === this.head) return
          this.head?.removeEventListener("click", this.tap)
          this.head = head
          head.addEventListener("click", this.tap)
        },
        start() {
          this.snoozed = this.el.hasAttribute("data-snoozed")
          this.fold(this.snoozed || read().includes(this.card.id))
        },
        // Set through LiveView, so a patch of the card keeps it.
        fold(folded) {
          if (folded) this.js().setAttribute(this.card, "data-folded", "")
          else this.js().removeAttribute(this.card, "data-folded")
          this.js().setAttribute(this.el, "aria-expanded", String(!folded))
          this.js().setAttribute(this.el, "aria-label", folded ? "Unfold" : "Fold")
        },
      }
    </script>
    """
  end

  # The dialog and the card a link points at stay open.
  defp folds?(id), do: not String.starts_with?(id, ["act-", "pinned-", "wb-"])

  defp tray_stack_class,
    do:
      "flex min-w-0 flex-1 flex-col items-start gap-1 desk:flex-row desk:flex-wrap desk:items-center desk:gap-x-2"

  @doc """
  A hold's number as a card shows it. Each machine counts its own, so the number of a linked one
  carries that machine's name.
  """
  @spec hold_ref(map(), String.t() | nil) :: String.t() | nil
  def hold_ref(%{ref: "" <> _ = ref}, "" <> _ = instance) do
    if instance == Ontic.Instances.name(), do: ref, else: instance <> "/" <> ref
  end

  def hold_ref(%{ref: ref}, _here), do: ref

  @doc "An id after the words that name its thing, muted and kept whole, as in a hold's tray."
  attr :ref, :string, required: true

  def ref_after(assigns) do
    ~H"""
    <span class="font-mono text-caption font-medium whitespace-nowrap text-graphite">{@ref}</span>
    """
  end

  @doc "Who a row comes from: the agent's icon, or a neutral tile for what is not an agent."
  attr :who, :map, required: true

  def row_who(%{who: %{pick: pick}} = assigns) when not is_nil(pick) do
    ~H"""
    <.agent_mark mark={@who.pick} size={20} />
    """
  end

  def row_who(assigns) do
    ~H"""
    <span
      class="grid size-5 shrink-0 place-items-center rounded-xs bg-well text-icon"
      aria-hidden="true"
    >
      <%= case @who[:tile] do %>
        <% :ticket -> %>
          <Glyphs.kind_glyph kind={:ticket} class="size-3" />
        <% :person -> %>
          <Glyphs.kind_glyph kind={:person} class="size-3" />
        <% :mcpd -> %>
          <.icon name="hero-shield-check-micro" class="size-3" />
        <% :command -> %>
          <.icon name="hero-command-line-micro" class="size-3" />
        <% :update -> %>
          <.icon name="hero-arrow-down-tray-micro" class="size-3" />
        <% :login -> %>
          <.icon name="hero-key-micro" class="size-3" />
        <% _other -> %>
          <.icon name="hero-inbox-micro" class="size-3" />
      <% end %>
    </span>
    """
  end

  ## Deep links

  @doc """
  Where a handover_step, digest or grade_run item opens
  (ontic.handover.item_opens_row): its project's Handover tab at the item's
  row, /projects/<slug>?tab=handover&item=<id>. Nil for any other item.
  """
  @spec handover_href(map(), String.t()) :: String.t() | nil
  def handover_href(%{kind: kind, id: id}, slug)
      when kind in [:handover_step, :digest, :grade_run],
      do: "/projects/#{slug}?" <> URI.encode_query(tab: "handover", item: id)

  def handover_href(_item, _slug), do: nil

  attr :text, :string, default: "No item matches this link."

  @doc "What a deep link to an id that matches no item reads; it neither raises nor redirects."
  def missing_item(assigns) do
    ~H"""
    <div
      id="item-missing"
      class="flex items-center gap-2.5 rounded-obj border border-dashed border-line-strong bg-raised px-4 py-3 text-body-sm text-ink-2"
    >
      <.icon name="hero-question-mark-circle" class="size-5 shrink-0 text-icon" />
      {@text}
    </div>
    """
  end

  # The digest's batch confirm (ontic.attention.routine_confirm): a bordered,
  # reversible action under the counts, so Thumbs up stays the one orange
  # action and still confirms nothing.
  attr :id, :string, required: true
  attr :row, :string, required: true
  attr :n, :integer, required: true
  attr :held, :map, required: true
  attr :review_path, :string, default: nil
  attr :down, :boolean, default: false
  attr :remote?, :boolean, default: false, doc: "a digest of a linked machine"
  attr :events_to, :any, default: nil

  defp routine_confirm(assigns) do
    assigns = assign(assigns, noun: if(assigns.n == 1, do: "fact", else: "facts"))

    ~H"""
    <div
      id={@id}
      class="grid gap-3 rounded-lg border border-line bg-canvas p-3 desk:flex desk:items-center desk:justify-between"
    >
      <div class="grid min-w-0 gap-0.5">
        <p class="text-body-sm text-ink">{@n} {@noun} from the backfill look routine.</p>
        <p class="text-meta text-graphite">
          None conflict, change a value you confirmed, or add a kind.
        </p>
        <p :if={line = held_line(@held)} id={@id <> "-held"} class="text-meta text-graphite">
          {line}
        </p>
      </div>
      <div class="flex shrink-0 gap-2 max-desk:flex-col">
        <.button
          id={@id <> "-confirm"}
          type="button"
          intent={:reversible}
          phx-click={if @remote?, do: "att_remote", else: "att_routine"}
          phx-target={@events_to}
          phx-value-decision={@remote? && "confirm"}
          phx-value-row={@row}
          disabled={@down}
          class={grow()}
        >
          Confirm {@n} {@noun}
        </.button>
        <.button
          :if={@review_path}
          id={@id <> "-review"}
          aria-label="Review facts in the project"
          intent={:tertiary}
          navigate={@review_path}
          class={grow()}
        >
          Review facts
        </.button>
      </div>
    </div>
    """
  end

  @held_order [:conflict, :changed, :new_kind, :domain]

  # "3 more need you: 2 conflicts and 1 new kind."
  defp held_line(held) do
    parts =
      for reason <- @held_order, n = Map.get(held, reason, 0), n > 0, do: held_part(reason, n)

    case parts do
      [] ->
        nil

      parts ->
        total = held |> Map.values() |> Enum.sum()
        "#{total} more need#{if total == 1, do: "s"} you: #{join_and(parts)}."
    end
  end

  defp held_part(:conflict, 1), do: "1 conflict"
  defp held_part(:conflict, n), do: "#{n} conflicts"
  defp held_part(:changed, n), do: "#{n} changed by an agent"
  defp held_part(:new_kind, 1), do: "1 new kind"
  defp held_part(:new_kind, n), do: "#{n} new kinds"
  defp held_part(:domain, n), do: "#{n} in another domain"

  defp join_and([one]), do: one
  defp join_and(parts), do: Enum.join(Enum.drop(parts, -1), ", ") <> " and " <> List.last(parts)
end
