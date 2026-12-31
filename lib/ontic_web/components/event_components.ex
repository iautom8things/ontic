defmodule OnticWeb.Components.EventComponents do
  @moduledoc """
  The pieces of /watches (ontic.web.shell.req.watches_page): the two tabs of Watches, the strip
  of sources, a subscription's row and the drawer with what it heard.
  """
  use OnticWeb, :html

  import OnticWeb.AskSheet, only: [ask_button: 1]
  import OnticWeb.ShellComponents, only: [lamp: 1]

  alias Ontic.{Events, Instances, Stamp}
  alias Ontic.Events.{Delivery, Filter, Lead, Subscription}
  alias Ontic.Fleet.Remote
  alias OnticWeb.{AskOperator, AskSheet, LinkedSubscriptions}

  ## Tabs

  attr :tab, :atom, required: true, values: [:subscriptions, :schedules]

  attr :count, :any, default: nil, doc: "how many subscriptions are open, nil until they are read"

  @doc "The two halves of Watches: what wakes an agent from outside, and what runs on a clock."
  def watches_tabs(assigns) do
    ~H"""
    <nav
      id="watches-tabs"
      aria-label={OnticWeb.Nav.watches()}
      class="-mx-4 mb-5 flex gap-1 border-b border-line px-2 sm:px-4 desk:mx-0 desk:px-0"
    >
      <.link
        :for={
          {key, label, path} <- [
            {:subscriptions, "Subscriptions", ~p"/watches"},
            {:schedules, "Schedules", ~p"/schedules"}
          ]
        }
        navigate={path}
        id={"watches-tab-#{key}"}
        aria-current={@tab == key && "page"}
        class={[
          "-mb-px inline-flex min-h-(--o-hit) shrink-0 items-center gap-1.5 border-b-2 px-3 text-body-sm font-semibold whitespace-nowrap transition-colors duration-(--o-dur-fast)",
          if(@tab == key,
            do: "border-ink text-ink",
            else: "border-transparent text-graphite hover:text-ink"
          )
        ]}
      >
        {label}
        <span
          :if={@count && key == :subscriptions}
          class="text-meta font-normal text-graphite tabular-nums"
        >
          {@count}
        </span>
      </.link>
    </nav>
    """
  end

  ## Sources

  attr :sources, :list, required: true
  attr :focus, :any, required: true
  attr :now, DateTime, required: true
  attr :listeners, :map, default: %{}, doc: "per source id, machines that listen with how many"

  attr :readers, :map,
    default: %{},
    doc: "per source id, the machines that can read it for this one"

  @doc """
  The logins that Ontic reads now, side by side, each with when it was read or why it cannot be.
  One that a linked machine reads says so, and one read for a linked machine says for which. More
  this machine does not know of who listens there. One that is kept here for other machines names
  the one that reads and those that stand by. A tap on the name opens its drawer.
  """
  def source_strip(assigns) do
    ~H"""
    <ul
      id="event-sources"
      aria-label="Sources"
      class="mb-4 flex flex-col divide-y divide-line rounded-xl border border-line bg-raised desk:flex-row desk:flex-wrap desk:divide-x desk:divide-y-0"
    >
      <li
        :for={source <- @sources}
        id={"event-source-" <> source.id}
        class="flex min-w-0 flex-1 basis-1/4 items-start gap-2 py-3 pr-2 pl-4"
      >
        <div class="grid min-w-0 flex-1 gap-0.5">
          <div class="flex min-w-0 flex-wrap items-center gap-x-2 gap-y-0.5">
            <.icon name="hero-signal-mini" class="size-4 shrink-0 text-icon" />
            <button
              type="button"
              id={"event-source-open-" <> source.id}
              data-control
              phx-click="open_source"
              phx-value-id={source.id}
              aria-haspopup="dialog"
              aria-label={"Who reads #{service(source)}, #{source.workspace}"}
              class="-my-2 flex min-h-(--o-hit) min-w-0 cursor-pointer items-center font-semibold text-ink hover:underline"
            >
              <span class="min-w-0 truncate">{service(source)}</span>
            </button>
            <.domain_tag :if={@focus == :all} domain={source.domain} />
          </div>
          <span class="min-w-0 text-meta text-ink-2 wrap-anywhere">
            {source.workspace}{if source.machine != "", do: ", #{there(source)}"}
          </span>
          <span
            :if={@readers[source.id]}
            id={"event-source-readers-" <> source.id}
            class="min-w-0 text-meta text-ink-2 wrap-anywhere"
          >
            {who_reads(source, @readers[source.id])}
          </span>
          <span
            :for={{machine, count} <- @listeners[source.id] || []}
            class="min-w-0 text-meta text-graphite wrap-anywhere"
          >
            {count} private {if count == 1, do: "listener", else: "listeners"} on {machine}
          </span>
          <.source_state source={source} readers={@readers[source.id] || []} />
          <span
            :if={state_of(source, @readers[source.id] || []) == nil}
            class="text-meta text-graphite"
            data-ink-fact
          >
            {read_words(source, @now)}
          </span>
          <span :if={gap = Events.gap(source)} class="text-meta text-ink-2" data-ink-fact>
            {gap_words(gap, @now)}
          </span>
        </div>
        <.ask_button
          id={"event-source-ask-" <> source.id}
          subject={ask_source(source, @now)}
          beside={"event-source-" <> source.id}
          size="sm"
        />
      </li>
    </ul>
    """
  end

  attr :source, :map, required: true
  attr :readers, :list, required: true

  # A machine that sleeps is no fault, and what happens meanwhile is read later.
  defp source_state(assigns) do
    assigns = assign(assigns, :state, state_of(assigns.source, assigns.readers))

    ~H"""
    <.lamp
      :if={@state}
      kind={elem(@state, 0)}
      variant={:text}
      class="min-w-0 shrink! whitespace-normal!"
      data-ink-fact
    >
      {elem(@state, 1)}
    </.lamp>
    """
  end

  defp state_of(source, readers) do
    leader = Enum.find(readers, &(&1.machine == source.reader))
    far = if source.reader == "", do: source.machine, else: source.reader

    cond do
      leader && Lead.standing(leader) == :away -> {"quiet", "Waiting on #{named(leader.machine)}"}
      source.error == nil -> nil
      far != "" and Events.Linked.away?(far, source.error) -> {"quiet", "Waiting on #{far}"}
      true -> {"stuck", source.error}
    end
  end

  defp there(source) do
    if Events.Home.given_here?(source),
      do: "kept by #{source.machine}",
      else: "read by #{source.machine}"
  end

  @hows ["on standby", "away", "signed out", "cannot read"]

  @doc "Which machine reads `source`, and how the others stand, in one line."
  @spec who_reads(map(), [map()]) :: String.t()
  def who_reads(source, readers) do
    # The one that reads now, when it can. Otherwise it stands with the others.
    {reads, others} =
      Enum.split_with(readers, &(&1.machine == source.reader and Lead.standing(&1) == :there))

    by = Enum.group_by(others, &how(Lead.standing(&1)))
    rest = for how <- @hows, there = by[how], do: "#{names(there)} #{how}"

    Enum.join(if(reads == [], do: rest, else: ["#{names(reads)} reads" | rest]), ", ")
  end

  defp how(:there), do: "on standby"
  defp how(:away), do: "away"
  defp how({:signed_out, _why}), do: "signed out"
  defp how({:unfit, _why}), do: "cannot read"

  defp names(readers), do: Enum.map_join(readers, " and ", &named(&1.machine))
  defp named(""), do: Instances.name()
  defp named(machine), do: machine

  @doc "The name of a source's service, as people write it."
  @spec service(%{provider: String.t()}) :: String.t()
  def service(%{provider: name}), do: String.capitalize(name)

  defp read_words(%{wait_until: %DateTime{} = until} = source, now) do
    if DateTime.after?(until, now),
      do: "Reads again #{Stamp.at(until, now)}",
      else: read_words(%{source | wait_until: nil}, now)
  end

  defp read_words(%{read_at: nil}, _now), do: "Not read yet"
  defp read_words(%{read_at: at}, now), do: "Read #{Stamp.ago(at, now)}"

  defp gap_words({since, nil}, now),
    do: "May have missed what happened since #{Stamp.stamp(since, now)}"

  defp gap_words({since, until}, now),
    do:
      "May have missed what happened from #{Stamp.stamp(since, now)} to #{Stamp.stamp(until, now)}"

  defp ask_source(source, now) do
    gap = Events.gap(source)

    %{
      about: "#{service(source)}, #{source.workspace}",
      hint: if(source.error, do: "Why can Ontic not read it?", else: "Who listens to this?"),
      facts:
        Enum.reject(
          [read_words(source, now), source.error, gap && gap_words(gap, now)],
          &is_nil/1
        ),
      to: AskOperator.receiver()
    }
  end

  attr :open, :map,
    required: true,
    doc: "the `source`, its `readers`, `moves`, an `error` and the machine it is `asking`"

  attr :now, DateTime, required: true

  @doc """
  The drawer of a source: who reads it, when it was read last, and for one with several machines
  how each stands, a button that lets another one read, and who read before.
  """
  def source_sheet(assigns) do
    assigns = assign(assigns, s: assigns.open.source, readers: assigns.open.readers)

    ~H"""
    <.sheet
      id="source-sheet"
      close="close_source"
      desk={:drawer}
      detents={[:large]}
      pad={false}
      role="dialog"
      aria-labelledby="source-title"
    >
      <header class="flex shrink-0 items-start gap-3 border-b border-line px-4 pt-2 pb-3 desk:pt-4">
        <.icon name="hero-signal" class="mt-0.5 size-5 shrink-0 text-icon" />
        <div class="min-w-0 flex-1">
          <h2 id="source-title" class="text-body font-semibold text-ink wrap-anywhere">
            {service(@s)}, {@s.workspace}
          </h2>
          <p class="text-meta text-ink-2 wrap-anywhere">
            {if @readers == [], do: reads_alone(@s), else: who_reads(@s, @readers)}
          </p>
        </div>
        <.icon_button
          id="source-close"
          icon="hero-x-mark"
          label="Close"
          phx-click="close_source"
          class="-my-2 -mr-2"
        />
      </header>
      <div class="grid min-h-0 flex-1 grid-cols-1 content-start gap-5 overflow-y-auto overscroll-contain px-4 py-4">
        <.source_state source={@s} readers={@readers} />
        <dl class="grid grid-cols-rows items-baseline gap-x-4 gap-y-2 text-meta">
          <dt class="text-graphite">Login</dt>
          <dd class="flex min-w-0 flex-wrap items-center gap-2 text-ink">
            <span class="min-w-0 wrap-anywhere">{@s.login}</span>
            <.domain_tag domain={@s.domain} />
          </dd>
          <dt class="text-graphite">Last read</dt>
          <dd id="source-read" class="text-ink">
            {if @s.read_at, do: Stamp.ago(@s.read_at, @now), else: "Not yet"}
          </dd>
          <dt :if={Events.gap(@s)} class="text-graphite">Gap</dt>
          <dd :if={gap = Events.gap(@s)} id="source-gap" class="text-ink">{gap_words(gap, @now)}</dd>
        </dl>
        <section
          :if={@readers != []}
          aria-labelledby="source-machines-title"
          class="grid grid-cols-1 gap-2"
        >
          <h3 id="source-machines-title" class="text-meta font-semibold text-ink">Machines</h3>
          <p :if={@open.error} id="source-error" class="text-meta text-stuck-ink wrap-anywhere">
            {@open.error}
          </p>
          <ul id="source-machines" class="divide-y divide-line rounded-xl border border-line">
            <li
              :for={reader <- @readers}
              id={"source-machine-" <> named(reader.machine)}
              class="flex min-w-0 items-start gap-3 py-2 pr-2 pl-4"
            >
              <.icon name="hero-computer-desktop-mini" class="mt-1.5 size-4 shrink-0 text-icon" />
              <div class="grid min-w-0 flex-1 gap-0.5 py-1">
                <span class="min-w-0 text-body-sm font-semibold text-ink wrap-anywhere">
                  {named(reader.machine)}
                </span>
                <span class="min-w-0 text-meta text-ink-2 wrap-anywhere">
                  {stands(reader, @s, @now)}
                </span>
              </div>
              <.button
                :if={reader.machine != @s.reader}
                id={"source-move-" <> named(reader.machine)}
                intent={:secondary}
                size="sm"
                aria-label={
                  if @open.asking != reader.machine,
                    do: "Move here: let #{named(reader.machine)} read #{service(@s)}, #{@s.workspace}"
                }
                phx-click="move_source"
                phx-value-machine={reader.machine}
                disabled={@open.asking != nil}
              >
                {if @open.asking == reader.machine,
                  do: "Asking #{named(reader.machine)}",
                  else: "Move here"}
              </.button>
            </li>
          </ul>
          <p class="text-meta text-graphite">
            {if match?([_, _ | _], @readers),
              do:
                "When the machine that reads sleeps, another one goes on after about a minute. #{named(@s.preferred)} reads again after it has answered for ten minutes.",
              else:
                "Only one machine has this login so far. Turn it on on a second one too and pick #{Instances.name()} there. That one then reads while #{named(@s.reader)} sleeps."}
          </p>
        </section>
        <section
          :if={@open.moves != []}
          aria-labelledby="source-moves-title"
          class="grid grid-cols-1 gap-2"
        >
          <h3 id="source-moves-title" class="text-meta font-semibold text-ink">History</h3>
          <ol id="source-moves" class="grid gap-2">
            <li :for={{move, next} <- with_next(@open.moves)} class="grid gap-0.5 text-meta">
              <span class="text-ink wrap-anywhere">{move_words(move)}</span>
              <span class="text-graphite">{move_time(move, next, @now)}</span>
            </li>
          </ol>
          <p :if={Enum.any?(@open.moves, &(&1.to == nil))} class="text-meta text-graphite">
            What happened while nobody could read is read afterwards.
          </p>
        </section>
      </div>
      <footer class="flex shrink-0 items-center border-t border-line px-4 pt-3 pb-safe-sheet">
        <.ask_button id="source-sheet-ask" subject={ask_source(@s, @now)} />
      </footer>
    </.sheet>
    """
  end

  defp reads_alone(%{machine: ""}), do: "#{Instances.name()} reads"
  defp reads_alone(source), do: String.capitalize(there(source))

  defp stands(reader, source, now) do
    reads? = reader.machine == source.reader

    case Lead.standing(reader) do
      {_kind, why} ->
        why

      :away ->
        if reads?, do: "Away, and no other machine can read", else: "Away"

      :there when reads? ->
        "Reads"

      :there ->
        if reader.machine == source.preferred && Lead.back_at(reader),
          do: "Back, reads again #{Stamp.at(Lead.back_at(reader), now)}",
          else: "On standby"
    end
  end

  # The newest first, so the one before it in the list ended it.
  defp with_next(moves), do: Enum.zip(moves, [nil | moves])

  defp move_words(%{to: nil, reason: :signed_out}),
    do: "Nobody could read, every login needed a sign-in"

  defp move_words(%{to: nil} = m), do: "Nobody could read, #{named(m.from)} did not answer"
  defp move_words(%{reason: :back} = m), do: "#{named(m.to)} reads again"
  defp move_words(%{reason: :owner} = m), do: "Moved to #{named(m.to)}"

  defp move_words(%{reason: :signed_out} = m),
    do: "#{named(m.to)} took over, #{named(m.from)} needed a sign-in"

  defp move_words(m), do: "#{named(m.to)} took over, #{named(m.from)} did not answer"

  defp move_time(%{to: nil, inserted_at: from}, %{inserted_at: to}, now),
    do: "#{Stamp.stamp(from, now)} to #{Stamp.stamp(to, now)}"

  defp move_time(%{to: nil, inserted_at: from}, nil, now), do: "Since #{Stamp.stamp(from, now)}"
  defp move_time(%{inserted_at: at}, _next, now), do: Stamp.stamp(at, now)

  ## A subscription

  attr :row, :map,
    required: true,
    doc:
      "its `subscription` with the source, `heard` and place, and the linked machine it is on as `instance`"

  attr :focus, :any, required: true
  attr :now, DateTime, required: true

  def subscription_row(assigns) do
    assigns = assign(assigns, s: assigns.row.subscription, title: headline(assigns.row))

    ~H"""
    <li
      id={"subscription-" <> @s.id}
      class={["flex gap-3 py-3 desk:px-4", @s.status == :ended && "opacity-70"]}
    >
      <.agent_mark mark={@row.mark} size={24} class="mt-2.5" />
      <div class="grid min-w-0 flex-1 grid-cols-1 gap-1">
        <div class="flex min-w-0 items-center gap-1">
          <button
            type="button"
            id={"subscription-open-" <> @s.id}
            data-control
            phx-click="open"
            phx-value-id={@s.id}
            aria-haspopup="dialog"
            class="flex min-h-(--o-hit) min-w-0 flex-1 cursor-pointer items-center text-left"
          >
            <span class="line-clamp-3 min-w-0 font-semibold text-ink wrap-anywhere">{@title}</span>
          </button>
          <span
            class="mr-2 ml-3 shrink-0 text-meta text-graphite tabular-nums max-desk:hidden"
            data-ink-fact
          >
            {activity(@row.heard, @now)}
          </span>
          <.ask_button
            :if={ask = ask_subscription(@row, @now)}
            id={"subscription-ask-" <> @s.id}
            subject={ask}
            beside={"subscription-" <> @s.id}
          />
          <.switch
            :if={@s.status != :ended}
            id={"subscription-switch-" <> @s.id}
            on={@s.status != :paused}
            label={"Listen for " <> @title}
            phx-click="toggle"
            phx-value-id={@s.id}
          />
          <.row_menu_button id={"subscription-more-" <> @s.id} row={"subscription-" <> @s.id} />
        </div>
        <div class="flex min-w-0 flex-wrap items-center gap-x-4 gap-y-1 text-meta text-ink-2">
          <.instance_tag :if={@row[:instance]} name={@row.instance} variant={:pill} whole />
          <.domain_tag :if={@focus == :all} domain={@s.source.domain} />
          <span class="min-w-0 wrap-anywhere">
            Wakes {@row.title}{if @s.crossing, do: ", which is personal"}
          </span>
          <span class="min-w-0 text-graphite wrap-anywhere">
            {service(@s.source)}, {@s.source.workspace}
          </span>
          <span class="text-graphite tabular-nums desk:hidden">{activity(@row.heard, @now)}</span>
          <.state row={@row} now={@now} />
        </div>
      </div>
    </li>
    """
  end

  attr :row, :map, required: true
  attr :now, DateTime, required: true

  defp state(assigns) do
    assigns = assign(assigns, :state, state_words(assigns.row, assigns.now))

    ~H"""
    <.lamp
      :if={@state}
      kind={elem(@state, 0)}
      variant={:text}
      class="min-w-0 shrink! whitespace-normal!"
      data-ink-fact
    >
      {elem(@state, 1)}
    </.lamp>
    """
  end

  @doc "What there is to say of a subscription beside that it listens: a lamp and its words, or nil."
  @spec state_words(map(), DateTime.t()) :: {String.t(), String.t()} | nil
  def state_words(%{subscription: %Subscription{status: :ended} = s}, now),
    do: {"quiet", "#{end_words(s.end_reason)}, #{Stamp.ago(s.ended_at, now)}"}

  def state_words(%{subscription: %{status: :paused, end_reason: "domain_changed"}}, _now),
    do: {"quiet", "Paused, its place moved to the other domain"}

  def state_words(%{subscription: %{status: :paused}}, _now), do: {"quiet", "Paused"}

  def state_words(%{subscription: %{muted_until: %DateTime{} = until} = s} = row, now) do
    if DateTime.after?(until, now),
      do: {"quiet", "Muted until #{Stamp.at(until, now)}"},
      else: state_words(%{row | subscription: %{s | muted_until: nil}}, now)
  end

  def state_words(%{subscription: %{source: %{connected: false} = source}}, _now),
    do: {"quiet", "#{service(source)} is not connected"}

  def state_words(%{subscription: %{source: %{error: "" <> _} = source}}, _now) do
    case state_of(source, []) do
      {"quiet", words} -> {"quiet", words}
      _broken -> {"stuck", "Its source cannot be read"}
    end
  end

  def state_words(%{heard: %{delivery: %Delivery{kind: :digest, status: :waiting} = d}}, now),
    do: {"turn", "Over 12 this hour, the rest comes in a digest #{Stamp.at(d.due_at, now)}"}

  def state_words(%{heard: %{delivery: %Delivery{status: :failed} = d}}, _now),
    do: {"stuck", "The last one did not arrive: #{d.reason}"}

  def state_words(%{subscription: %{status: :starting} = s} = row, _now) do
    if Events.included?(s.source, s.filter),
      do: {"quiet", "Starting"},
      else: {"quiet", "Waits, Include DMs is off in Settings#{on(row)}"}
  end

  def state_words(_listens, _now), do: nil

  defp on(%{instance: name}), do: " on " <> name
  defp on(_here), do: nil

  defp end_words("unsubscribed"), do: "Unsubscribed"
  defp end_words("domain_changed"), do: "Ended, its place moved to the other domain"

  defp end_words("crossing_closed"),
    do: "Ended, work may not reach a personal place here any more"

  defp end_words("expired"), do: "Ended at its time"
  defp end_words("moved_away"), do: "Ended, its thread moved to another machine"
  defp end_words(reason), do: "Ended, " <> String.replace(reason || "no reason kept", "_", " ")

  defp activity(%{last: nil}, _now), do: "No matches yet"
  defp activity(%{last: at, since: 0}, now), do: Stamp.ago(at, now)
  defp activity(%{last: at, since: today}, now), do: "#{Stamp.ago(at, now)}, #{today} today"

  @doc "What a subscription listens for, in one line."
  @spec headline(map()) :: String.t()
  def headline(%{subscription: %{filter: filter, source: source}}) do
    where = words(Enum.map(filter["resources"] || [], &place/1))

    what =
      [
        words(Enum.map(filter["kinds"] || [], &Events.kind_words(source.provider, &1))),
        filter["text_any"] && words(Enum.map(filter["text_any"], &~s("#{&1}"))),
        filter["actors"] && "from " <> words(filter["actors"]),
        filter["subjects"] && "about " <> words(filter["subjects"])
      ]
      |> Enum.reject(&(&1 in [nil, ""]))
      |> Enum.join(", ")

    case {where, what} do
      {"", ""} -> "Everything"
      {where, ""} -> where
      {"", what} -> what
      {where, what} -> where <> ": " <> what
    end
  end

  defp place(name), do: if(name == Filter.direct(), do: "All direct messages", else: name)

  defp words(nil), do: ""
  defp words(values), do: Enum.join(values, ", ")

  @doc "A row as one line of text, for a question about the page."
  @spec row_text(map(), DateTime.t()) :: String.t()
  def row_text(%{subscription: s} = row, now) do
    state = with {_kind, words} <- state_words(row, now), do: words

    [
      headline(row),
      "wakes #{row.title}",
      "#{service(s.source)}, #{s.source.workspace}",
      row[:instance] && "Machine: #{row.instance}",
      activity(row.heard, now),
      state
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(". ")
  end

  defp ask_subscription(row, now) do
    if to = AskSheet.receiver(row.name, row.path) do
      %{
        about: "the subscription to " <> headline(row),
        hint: "What did you do with the last one?",
        facts: [row_text(row, now)],
        to: to
      }
    end
  end

  ## The drawer

  attr :open, :map, required: true, doc: "the `row` and its `matches`"
  attr :now, DateTime, required: true

  def subscription_sheet(assigns) do
    assigns = assign(assigns, row: assigns.open.row, s: assigns.open.row.subscription)

    ~H"""
    <.sheet
      id="subscription-sheet"
      close="close"
      desk={:drawer}
      detents={[:large]}
      pad={false}
      role="dialog"
      aria-labelledby="subscription-title"
    >
      <header class="flex shrink-0 items-start gap-3 border-b border-line px-4 pt-2 pb-3 desk:pt-4">
        <.agent_mark mark={@row.mark} size={24} class="mt-0.5" />
        <div class="min-w-0 flex-1">
          <h2 id="subscription-title" class="text-body font-semibold text-ink wrap-anywhere">
            {headline(@row)}
          </h2>
          <p class="text-meta text-ink-2 wrap-anywhere">
            Wakes {@row.title} from {service(@s.source)}, {@s.source.workspace}
          </p>
        </div>
        <.icon_button
          id="subscription-close"
          icon="hero-x-mark"
          label="Close"
          phx-click="close"
          class="-my-2 -mr-2"
        />
      </header>
      <div class="grid min-h-0 flex-1 grid-cols-1 content-start gap-5 overflow-y-auto overscroll-contain px-4 py-4">
        <.state row={@row} now={@now} />
        <dl class="grid grid-cols-rows items-baseline gap-x-4 gap-y-2 text-meta">
          <dt class="text-graphite">Wakes</dt>
          <dd class="flex min-w-0 flex-wrap items-center gap-2 text-ink">
            <.link
              :if={@row.path}
              navigate={@row.path}
              class="min-w-0 font-semibold underline wrap-anywhere"
            >
              {@row.title}
            </.link>
            <span :if={!@row.path}>{@row.title}</span>
          </dd>
          <dt class="text-graphite">Source</dt>
          <dd class="flex min-w-0 flex-wrap items-center gap-2 text-ink">
            <span class="min-w-0 wrap-anywhere">
              {service(@s.source)}, {@s.source.workspace}, as {@s.source.login}
            </span>
            <.domain_tag domain={@s.source.domain} />
          </dd>
          <dt :if={@row[:instance]} class="text-graphite">Machine</dt>
          <dd :if={@row[:instance]} id="subscription-instance" class="min-w-0 text-ink">
            <.instance_tag name={@row.instance} variant={:pill} whole />
          </dd>
          <%!-- The strip above the list shows this for the logins of this machine. --%>
          <dt :if={@row[:instance] && @s.source.error} class="text-graphite">Error</dt>
          <dd
            :if={@row[:instance] && @s.source.error}
            id="subscription-error"
            class="text-ink wrap-anywhere"
          >
            {@s.source.error}
          </dd>
          <dt :if={@s.crossing} class="text-graphite">Crosses</dt>
          <dd :if={@s.crossing} id="subscription-crossing" class="text-ink">
            Work messages reach a personal agent
          </dd>
          <dt class="text-graphite">Outside text</dt>
          <dd id="subscription-outside-text" class="text-ink">
            {if @s.source.outside_text,
              do: "The agent gets what authors from outside write, marked as data",
              else: "The agent gets facts and the link alone when an author is from outside"}
          </dd>
          <dt :if={@s.expires_at && @s.status != :ended} class="text-graphite">Ends</dt>
          <dd :if={@s.expires_at && @s.status != :ended} id="subscription-ends" class="text-ink">
            {Stamp.stamp(@s.expires_at, @now)}
          </dd>
          <dt :if={@s.echoes > 0} class="text-graphite">Ignored</dt>
          <dd :if={@s.echoes > 0} id="subscription-echoes" class="text-ink">
            {@s.echoes} {if @s.echoes == 1, do: "post", else: "posts"} by this login itself, such as an agent's
          </dd>
          <dt :if={Events.gap(@s.source)} class="text-graphite">Gap</dt>
          <dd :if={gap = Events.gap(@s.source)} id="subscription-gap" class="text-ink">
            {gap_words(gap, @now)}
          </dd>
          <dt class="text-graphite">Since</dt>
          <dd class="text-ink">{Stamp.stamp(@s.inserted_at, @now)}</dd>
        </dl>
        <section aria-labelledby="subscription-filter-title" class="grid grid-cols-1 gap-2">
          <h3 id="subscription-filter-title" class="text-meta font-semibold text-ink">Filter</h3>
          <ul class="flex flex-wrap gap-1.5">
            <li
              :for={chip <- chips(@s)}
              class="min-w-0 rounded-sm bg-well px-2 py-1 text-meta text-ink wrap-anywhere"
            >
              {chip}
            </li>
          </ul>
          <details
            id={"subscription-json-" <> @s.id}
            phx-mounted={JS.ignore_attributes("open")}
            class="min-w-0"
          >
            <summary class="flex min-h-(--o-hit) w-fit cursor-pointer items-center text-meta font-semibold text-ink-2">
              View JSON
            </summary>
            <pre class="overflow-x-auto rounded-sm bg-well p-3 text-meta text-ink">{Jason.encode!(@s.filter, pretty: true)}</pre>
          </details>
        </section>
        <section aria-labelledby="subscription-matches-title" class="grid grid-cols-1 gap-2">
          <h3 id="subscription-matches-title" class="text-meta font-semibold text-ink">
            Recent matches
          </h3>
          <p
            :if={@open.matches == :asked}
            id="subscription-matches-asked"
            class="flex items-center gap-2 text-body-sm text-graphite"
          >
            <.spinner /> Asking {@row.instance}
          </p>
          <p
            :if={match?({:error, _why}, @open.matches)}
            id="subscription-matches-failed"
            class="text-body-sm text-ink-2 wrap-anywhere"
          >
            {elem(@open.matches, 1)}
          </p>
          <p :if={@open.matches == []} id="subscription-matches-empty" class="text-body-sm text-ink-2">
            {no_matches(@s)}
          </p>
          <ul
            :if={match?([_ | _], @open.matches)}
            id="subscription-matches"
            class="divide-y divide-line rounded-xl border border-line"
          >
            <.match_row
              :for={found <- @open.matches}
              found={found}
              instance={@row[:instance]}
              service={@s.source.provider}
              now={@now}
            />
          </ul>
        </section>
      </div>
      <footer class="flex shrink-0 items-center justify-between gap-2 border-t border-line px-4 pt-3 pb-safe-sheet">
        <.ask_button
          :if={ask = ask_subscription(@row, @now)}
          id="subscription-sheet-ask"
          subject={ask}
        />
        <span :if={@s.status != :ended} class="flex items-center gap-2">
          <.button
            id="subscription-unsubscribe"
            intent={:tertiary}
            phx-click="unsubscribe"
            phx-value-id={@s.id}
          >
            Unsubscribe
          </.button>
          <.button
            :if={LinkedSubscriptions.changes?(@row)}
            id="subscription-change"
            intent={:secondary}
            phx-click="change"
            phx-value-id={@s.id}
          >
            Change
          </.button>
        </span>
      </footer>
    </.sheet>
    """
  end

  # A pause and an end take the events of a source away once nobody else listens to it.
  defp no_matches(%{status: status}) when status in [:paused, :ended],
    do: "Nothing is kept here now. Ontic deletes events that nobody listens to any more."

  defp no_matches(_listens), do: "Nothing matched yet. Only what happens from now on counts."

  @fields [
    {"resources", "In "},
    {"kinds", ""},
    {"text_any", "Says "},
    {"actors", "From "},
    {"subjects", "About "}
  ]

  defp chips(%{filter: filter}) when filter == %{}, do: ["Everything"]

  defp chips(%{filter: filter, source: source}) do
    for {field, label} <- @fields, value <- filter[field] || [] do
      cond do
        field == "kinds" -> source.provider |> Events.kind_words(value) |> capitalized()
        value == Filter.direct() -> place(value)
        true -> label <> value
      end
    end
  end

  @doc "`words` with a capital first. A name inside keeps its own."
  @spec capitalized(String.t()) :: String.t()
  def capitalized(words) do
    {first, rest} = String.split_at(words, 1)
    String.upcase(first) <> rest
  end

  attr :found, :map, required: true
  attr :instance, :string, required: true, doc: "the linked machine that has it, or nil"
  attr :service, :string, required: true
  attr :now, DateTime, required: true

  defp match_row(assigns) do
    assigns = assign(assigns, record: assigns.found.match.record, turn: assigns.found.turn)

    ~H"""
    <li id={"match-" <> @found.match.id} class="grid grid-cols-1 gap-1 px-3 py-3 text-meta">
      <div class="flex items-baseline justify-between gap-3">
        <span class="min-w-0 font-semibold text-ink wrap-anywhere">{@record.actor || "Unknown"}</span>
        <span class="shrink-0 text-graphite" title={Stamp.exact(@record.at)}>
          {Stamp.ago(@record.at, @now)}
        </span>
      </div>
      <p class="text-ink-2 wrap-anywhere">
        {[@record.resource, Events.kind_words(@service, @record.kind), @record.subject]
        |> Enum.reject(&is_nil/1)
        |> Enum.join(", ")}
      </p>
      <p :if={@record.text} class="line-clamp-3 text-ink wrap-anywhere">{@record.text}</p>
      <div class="flex flex-wrap items-center justify-between gap-x-3 gap-y-1">
        <span class="flex flex-wrap items-center gap-2">
          <span :if={@record.outside} class="rounded-sm bg-well px-1.5 text-caption text-ink-2">
            From outside
          </span>
          <.link
            :if={match?("https://" <> _, @record.url || "")}
            href={@record.url}
            target="_blank"
            rel="noopener noreferrer"
            class="font-semibold text-ink underline"
          >
            Open
          </.link>
        </span>
        <.link
          :if={@turn}
          navigate={"#{session_path(@instance, @turn.session_id)}#t-#{@turn.seq}"}
          class="font-semibold text-ink underline"
        >
          Turn {@turn.seq}
        </.link>
        <span :if={!@turn} class="text-graphite">{became(@found.match.delivery, @now)}</span>
      </div>
    </li>
    """
  end

  defp session_path(nil, id), do: "/sessions/" <> id
  defp session_path(instance, id), do: Remote.session_path(instance, id)

  defp became(%Delivery{status: :woken}, _now), do: "Sent, not read yet"
  defp became(%Delivery{status: :failed, reason: why}, _now), do: "Did not arrive: #{why}"
  defp became(%Delivery{status: :dropped, reason: why}, _now), do: "Not sent: #{why}"

  defp became(%Delivery{kind: :digest, due_at: at}, now),
    do: "In the digest #{Stamp.at(at, now)}"

  defp became(%Delivery{}, _now), do: "On its way"
  defp became(nil, _now), do: nil
end
