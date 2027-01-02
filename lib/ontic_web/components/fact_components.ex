defmodule OnticWeb.FactComponents do
  @moduledoc """
  Facts on a page: the fact row, the fact panel, the citation chip and the
  fact toast with Undo (ontic.web.project).

  The fact panel is a `Surfaces.sheet/1` (`desk={:inline}`): inline beside
  the project's lists from the panel breakpoint (1248 px), where the rows
  keep about 480 px, and over the page from the right edge below it, from
  761 px. Below that it is a bottom sheet (ontic.web.project.req.phone_sheet):
  the .Overlay hook opens it at 64 percent of the viewport and lets its grab
  bar drag it to 92 percent or down to close; its header stays put while the
  body scrolls, and Confirm, Correct and Override sit pinned at the bottom
  in equal columns, each at least 44 px tall. The panel is open while the
  URL carries ?fact=, so Back closes it before it changes the route and a
  route change closes it.

  The chip (ontic.web.project.req.chip_states) reads its source's label:
  dashed while the fact is unreviewed, solid once confirmed or corrected,
  "Changed to <value>" for a corrected fact, "Retracted" struck for one
  the owner retracted, struck for a replaced one,
  with the source-gone mark on a fact whose source is gone, and "Unknown
  fact" with the ref muted after it, a quiet graphite chip behind a slashed
  glyph that opens nothing, for a ref no fact holds: a citation Ontic cannot
  resolve is not a failure, so it is never red.
  On the phone its hit area is 44 px tall.

  Every toast control draws on the seed-only --o-safe-* tokens.
  """
  use OnticWeb, :html

  import OnticWeb.ShellComponents, only: [lamp: 1]

  alias Ontic.Ontology.{Fact, Node, Qualifiers}
  alias Ontic.Stamp
  alias OnticWeb.{Glyphs, ObjectComponents}

  @doc "The glyph marks a fact carries: unreviewed, conflict, gone, replaced, changed."
  @spec marks(Fact.t()) :: [atom()]
  def marks(%{marks: marks}), do: marks

  def marks(fact) when is_map(fact) do
    [
      fact.review == :unreviewed && fact.status != :conflict && not fact.agent_changed &&
        :unreviewed,
      fact.status == :conflict && :conflict,
      fact.source_gone && :gone,
      (fact.status == :replaced or fact.retired_at != nil) && :replaced,
      fact.agent_changed && fact.review == :unreviewed && :changed
    ]
    |> Enum.filter(& &1)
  end

  @doc """
  A fact's review state as words. A fact no longer read says why: the owner
  retracted it, put it away, a merge folded it into another, or they corrected it.
  """
  @spec review_label(Fact.t(), String.t() | nil) :: String.t()
  def review_label(%{retired_at: %DateTime{}} = fact, _changed_by),
    do: ended_label(fact) || "Corrected"

  def review_label(%{status: :replaced, end_reason: :merged}, _changed_by), do: "Merged"

  def review_label(%{agent_changed: true, review: :unreviewed}, by),
    do: "Changed by #{by || "an agent"}"

  def review_label(%{review: :unreviewed}, _by), do: "Unreviewed"
  def review_label(%{review: :confirmed}, _by), do: "Confirmed"
  def review_label(%{review: :corrected}, _by), do: "Corrected by you"
  def review_label(%{review: :overridden}, _by), do: "Overridden by you"

  @doc """
  A fact row: the item's kind glyph with the fact's marks, the statement, a
  line with the date and its sources, and its lamps, Premise changed among
  them while the fact needs review. It patches to ?fact=.
  The row whose panel is `open` is the selected one: aria-current and the
  2 px leading ink bar (`current_bar(:row)`), never a fill a hover could
  match (ontic.web.shell.req.current_state).
  """
  attr :fact, :map, required: true
  attr :statement, :string, required: true
  attr :glyph, :atom, required: true
  attr :sub, :string, default: nil
  attr :href, :string, required: true
  attr :open, :boolean, default: false
  attr :changed_by, :string, default: nil

  attr :review_context, :string, default: nil

  def fact_row(assigns) do
    ~H"""
    <.link
      patch={@href}
      id={"fact-row-#{@fact.ref}"}
      aria-current={@open && "true"}
      class={[
        "group flex min-h-(--o-row) items-center gap-3 rounded-lg px-3 py-2.5 transition-colors duration-(--o-dur-fast) hover:bg-hover",
        current_bar(:row)
      ]}
    >
      <span class="grid size-7 shrink-0 place-items-center rounded-md bg-well" aria-hidden="true">
        <Glyphs.kind_glyph kind={@glyph} marks={marks(@fact)} class="size-3.5" />
      </span>
      <span class="flex min-w-0 flex-1 flex-col gap-0.5">
        <span class="text-body-sm leading-body-sm text-ink">{@statement}</span>
        <span :if={@sub} class="truncate text-meta text-graphite">{@sub}</span>
      </span>
      <span class="hidden shrink-0 items-center gap-3 sm:flex">
        <.fact_lamps
          :if={@review_context != "unreviewed" or @fact.source_gone}
          fact={@fact}
          changed_by={@changed_by}
        />
      </span>
      <.icon
        name="hero-chevron-right-mini"
        class="size-4 shrink-0 text-icon"
      />
    </.link>
    """
  end

  attr :fact, :map, required: true
  attr :changed_by, :string, default: nil

  @doc "The lamps of a fact's row: what waits on it, and that it was corrected."
  def fact_lamps(assigns) do
    ~H"""
    <.lamp :if={@fact.status == :conflict} kind="turn" variant={:text}>Conflict</.lamp>
    <.lamp
      :if={@fact.agent_changed and @fact.review == :unreviewed and @fact.status != :conflict}
      kind="turn"
      variant={:text}
    >
      {review_label(@fact, @changed_by)}
    </.lamp>
    <.lamp :if={needs_review?(@fact)} kind="turn" variant={:text}>{review_why(@fact)}</.lamp>
    <.lamp :if={@fact.source_gone} kind="quiet" variant={:text}>Source gone</.lamp>
    <.lamp :if={:unreviewed in marks(@fact)} kind="quiet" variant={:text}>Unreviewed</.lamp>
    <.lamp
      :if={@fact.review == :corrected and is_nil(@fact.retired_at)}
      kind="done"
      variant={:text}
    >
      Corrected
    </.lamp>
    """
  end

  @doc """
  A fact chip: a citation in prose for a [[f-...]] marker, or a fact a run
  wrote under its line. `fact` is nil for a ref no fact holds; `now` is
  the current value of a retired fact; `label` the words it reads and
  `glyph` the kind glyph it shows (a source by default). It is 24 px tall
  in its line, with a 44 px hit ring on the phone that takes no layout
  space, and truncates with an ellipsis.
  """
  attr :ref, :string, required: true
  attr :fact, :any, default: nil
  attr :label, :string, default: nil
  attr :glyph, :atom, default: :source
  attr :now, :string, default: nil
  attr :href, :string, default: nil
  attr :id, :string, default: nil

  attr :patch, :boolean, default: false

  def chip(%{fact: nil} = assigns) do
    ~H"""
    <span
      id={@id || "chip-#{@ref}"}
      data-chip="unknown"
      class="o-chip relative inline-flex h-(--o-av-24) max-w-full items-center gap-1.5 rounded-sm bg-well px-2 text-meta leading-flat font-medium whitespace-nowrap text-graphite"
    >
      <.icon name="hero-no-symbol-micro" class="size-3.5 shrink-0" />
      <span class="min-w-0 truncate">
        Unknown fact <span class="font-mono text-caption">{@ref}</span>
      </span>
    </span>
    """
  end

  # Another machine's fact that nothing opens here, so its chip is no link.
  def chip(%{fact: %{state: _}, href: nil} = assigns) do
    assigns = assign(assigns, :state, assigns.fact.state)

    ~H"""
    <span
      id={@id || "chip-#{@ref}"}
      data-chip={@state}
      class={chip_class(@state)}
    >
      <.chip_words state={@state} fact={@fact} glyph={@glyph} now={@now} label={@label || @ref} />
    </span>
    """
  end

  def chip(assigns) do
    assigns = assign(assigns, :state, chip_state(assigns.fact))

    ~H"""
    <.link
      navigate={unless @patch, do: @href}
      patch={if @patch, do: @href}
      id={@id || "chip-#{@ref}"}
      data-chip={@state}
      class={["hover:bg-hover", chip_class(@state)]}
    >
      <.chip_words state={@state} fact={@fact} glyph={@glyph} now={@now} label={@label || @ref} />
    </.link>
    """
  end

  defp chip_class(state) do
    [
      "o-chip group relative inline-flex h-(--o-av-24) max-w-full items-center gap-1.5 rounded-sm border bg-raised px-2 text-meta leading-flat font-medium whitespace-nowrap text-ink no-underline transition-colors",
      if(state == "unreviewed", do: "border-dashed border-mark", else: "border-line-strong")
    ]
  end

  attr :state, :string, required: true
  attr :fact, :map, required: true
  attr :glyph, :atom, required: true
  attr :now, :string, required: true
  attr :label, :string, required: true

  defp chip_words(assigns) do
    ~H"""
    <Glyphs.kind_glyph kind={@glyph} marks={marks(@fact)} class="size-3" />
    <span class={[
      "min-w-0 truncate",
      @state in ["replaced", "retracted"] && "text-graphite line-through"
    ]}>
      {chip_text(@state, @now, @label)}
    </span>
    """
  end

  defp chip_text("retired", now, label) when now in [nil, ""], do: "Changed: #{label}"
  defp chip_text("retired", now, _label), do: "Changed to #{now}"
  defp chip_text("retracted", _now, label), do: "Retracted: #{label}"
  defp chip_text("put_away", _now, label), do: "Put away: #{label}"
  defp chip_text(_state, _now, label), do: label

  @doc "How a fact's chip reads: retracted, put_away, retired, replaced, unreviewed or solid."
  @spec chip_state(Fact.t() | %{state: String.t()}) :: String.t()
  def chip_state(%{state: state}), do: state
  def chip_state(%Fact{end_reason: :retracted}), do: "retracted"
  def chip_state(%Fact{end_reason: :put_away}), do: "put_away"
  def chip_state(%Fact{retired_at: %DateTime{}}), do: "retired"
  def chip_state(%Fact{status: :replaced}), do: "replaced"
  def chip_state(%Fact{review: :unreviewed}), do: "unreviewed"
  def chip_state(%Fact{}), do: "solid"

  @doc """
  The fact panel. `panel` is `OnticWeb.ProjectLive.Facts.panel/1`'s map
  with labels resolved by the caller: `statement`, `glyph`, `sources`
  (each with `label`, `at`, `excerpt`, `gone` and `href`), `history`
  and `links` (each with `label`, `glyph` and `href`, or `fold` and
  `count`). While the fact sits in an open conflict (`conflict_card`,
  `Ontic.Attention.conflict/1`'s map), the conflict's title heads the
  panel, the sides carry the values and their review states, and the open
  fact's side carries the ink bar, so the panel says each once.

  A fact's qualifiers read under its statement, one label and value each.
  A fact derived from another that was since replaced or taken back
  (`needs_review`, `Ontic.Ontology.review_state/2`) carries a Premise
  changed lamp and a note asking them to check it, above the changed
  premises (`premises`, each with `label`, `glyph`, `change`, `ref` and
  `href`), each opening its fact, and Confirm shows even on a fact they
  confirmed before.
  A pull request the fact links shows what GitHub said when Ontic last
  checked, marked live, and a person it links shows the accounts linked to
  them (`Ontic.Ontology.with_live/2`). Neither is a fact, so neither has
  sources or History.
  """
  attr :panel, :map, required: true
  attr :close, :string, required: true
  attr :correcting, :any, default: nil, doc: "the correction form while Correct is open"
  attr :combining, :string, default: nil, doc: "the Combine editor's text while it is open"

  attr :readonly, :boolean,
    default: false,
    doc: "a linked machine's fact beside a thread: a drawer with no actions and no History"

  attr :acts, :list,
    default: nil,
    doc:
      "with `readonly`, what that machine lets the owner do with it: :confirm, :correct and :retire"

  attr :target, :any, default: nil, doc: "the component that takes the taps, or the page"

  slot :note, doc: "what stands above the statement, such as what a tap did"

  attr :memory, :string, default: nil, doc: "with `readonly`, the page here that acts on the fact"

  def fact_panel(%{acts: acts} = assigns) do
    assigns =
      assign(assigns,
        fact: assigns.panel.fact,
        conflict_events: %{
          keep: "conflict-keep",
          combine: "conflict-combine",
          edit: "conflict-edit",
          save: "conflict-save",
          cancel: "conflict-cancel"
        },
        confirm?: if(acts, do: :confirm in acts, else: confirm?(assigns.panel)),
        override?: acts == nil and override?(assigns.panel),
        correct?: if(acts, do: :correct in acts, else: retract?(assigns.panel.fact)),
        retract?: if(acts, do: :retire in acts, else: retract?(assigns.panel.fact)),
        conflict_card: assigns.panel[:conflict_card]
      )

    ~H"""
    <.sheet
      id="fact-panel"
      width={:panel}
      close={JS.patch(@close)}
      desk={if @readonly, do: :drawer, else: :inline}
      detents={[:medium, :large]}
      key={@panel.fact.ref}
      pad={false}
      role="dialog"
      aria-labelledby="fact-statement"
    >
      <header
        id="fact-panel-head"
        class="flex shrink-0 items-center gap-2 border-b border-line px-4 pt-2 pb-3 desk:pt-3.5"
      >
        <span class="grid size-7 shrink-0 place-items-center rounded-md bg-well" aria-hidden="true">
          <Glyphs.kind_glyph kind={@panel.glyph} marks={marks(@fact)} class="size-3.5" />
        </span>
        <span class="flex min-w-0 flex-1 flex-wrap items-center gap-x-3 gap-y-1">
          <.lamp :if={!@conflict_card} id="fact-review" kind={review_kind(@fact)} variant={:text}>
            {review_label(@fact, @panel.changed_by)}
          </.lamp>
          <.lamp :if={@fact.status == :conflict} kind="turn" variant={:text}>Conflict</.lamp>
          <.lamp :if={needs_review?(@fact)} id="fact-premise-changed" kind="turn" variant={:text}>
            {review_why(@fact)}
          </.lamp>
          <.lamp
            :if={@fact.status == :replaced and @fact.end_reason != :merged}
            kind="quiet"
            variant={:text}
          >
            Replaced
          </.lamp>
          <.lamp :if={@fact.source_gone} kind="quiet" variant={:text}>Source gone</.lamp>
        </span>
        <span class="text-caption text-graphite tabular-nums">{@fact.ref}</span>
        <.icon_button patch={@close} id="fact-close" icon="hero-x-mark-mini" label="Close" size="sm" />
      </header>

      <div
        id="fact-panel-body"
        class="min-h-0 flex-1 overflow-y-auto overscroll-contain px-4 pt-3.5 pb-6"
      >
        {render_slot(@note)}
        <%= if @correcting do %>
          <.form
            for={@correcting}
            id="correct-form"
            phx-submit="save-correction"
            phx-target={@target}
            class="mb-4"
          >
            <label for="correct-value" class="mb-1.5 block text-meta font-semibold text-graphite">
              {if @fact.predicate == "agreement", do: "Change decision", else: "Correct the value"}
            </label>
            <.input
              bare
              field={@correcting[:value]}
              id="correct-value"
              autocomplete="off"
              phx-mounted={JS.focus()}
            />
            <p class="mt-1.5 text-meta text-graphite">
              The old value stays in History, and agents stop reading it.
            </p>
          </.form>
        <% else %>
          <h3 :if={@panel[:decision]} class="text-meta font-semibold text-graphite">Decision</h3>
          <p
            id="fact-statement"
            class={[
              "text-lead leading-lead font-semibold text-ink",
              (@fact.status == :replaced or @fact.retired_at) && "text-graphite line-through"
            ]}
          >
            {if(@conflict_card, do: @conflict_card.title, else: @panel.statement)}
          </p>
        <% end %>

        <p
          :if={@fact.predicate == "agreement" && @panel.changed_by}
          class="mt-2 text-meta text-graphite"
        >
          Decided by {@panel.changed_by}
        </p>
        <p
          :if={is_boolean(@panel[:in_session_context])}
          id="fact-session-context"
          data-session-context={if(@panel.in_session_context, do: "in", else: "out")}
          class="mt-2 flex items-center gap-1.5 text-meta text-graphite"
        >
          <.lamp kind={if(@panel.in_session_context, do: "done", else: "quiet")} variant={:text}>
            {if @panel.in_session_context, do: "In session context", else: "Not in session context"}
          </.lamp>
        </p>
        <dl
          :if={qualifier_rows(@fact) != []}
          id="fact-qualifiers"
          class="mt-2 flex flex-wrap gap-x-4 gap-y-1 text-body-sm"
        >
          <div :for={{key, label, value} <- qualifier_rows(@fact)} class="flex min-w-0 gap-1.5">
            <dt class="shrink-0 text-graphite">{label}</dt>
            <dd id={"fact-qualifier-#{key}"} class="min-w-0 break-words text-ink">{value}</dd>
          </div>
        </dl>

        <p :if={@panel.now} id="fact-now" class="mt-2 text-body-sm text-ink-2">
          Changed to <b class="font-semibold text-ink">{@panel.now}</b>
        </p>
        <p
          :if={@override?}
          id="fact-changed-note"
          class="mt-3 rounded-lg bg-well px-3 py-2.5 text-body-sm text-ink-2"
        >
          {@panel.changed_by || "An agent"} changed this after you confirmed or corrected it. Override puts your value back, and History keeps the agent's value.
        </p>
        <section
          :if={there_note(@fact) && !@readonly && !@conflict_card}
          id="fact-there"
          class="mt-3 grid grid-cols-1 justify-items-start gap-2 rounded-lg bg-well px-3 py-2.5"
        >
          <p class="min-w-0 text-body-sm text-ink-2 wrap-anywhere">
            {there_note(@fact)}
          </p>
          <.button
            :if={@fact.there.what != "replaces"}
            id="fact-as-there"
            intent={:secondary}
            size="sm"
            phx-click="as-there"
            phx-target={@target}
            phx-value-ref={@fact.ref}
          >
            {if @fact.there.what == "ended", do: "End it here too", else: "Take the change"}
          </.button>
        </section>
        <section
          :if={needs_review?(@fact) and (!there_note(@fact) or @panel[:premises] not in [nil, []])}
          id="fact-premise-note"
          class="mt-3 rounded-lg bg-well px-3 py-2.5"
        >
          <p class="text-body-sm text-ink-2">{premise_note(@panel[:premises] || [])}</p>
          <ul :if={@panel[:premises] not in [nil, []]} class="mt-1.5 -mx-2 flex flex-col">
            <li :for={premise <- @panel.premises}>
              <.link
                patch={premise.href}
                id={"fact-premise-#{premise.ref}"}
                class="flex min-h-(--o-control) items-center gap-2 rounded-md px-2 py-1.5 text-body-sm text-ink transition-colors duration-(--o-dur-fast) hover:bg-hover max-desk:min-h-(--o-hit)"
              >
                <Glyphs.kind_glyph kind={premise.glyph} class="size-3.5 shrink-0 self-start mt-1" />
                <span class="flex min-w-0 flex-1 flex-col gap-0.5">
                  <span class="break-words">{premise.label}</span>
                  <span class="flex items-center gap-2 text-caption text-graphite">
                    {premise.change}
                    <ObjectComponents.ref_after ref={premise.ref} />
                  </span>
                </span>
                <.icon name="hero-chevron-right-mini" class="size-4 shrink-0 text-icon" />
              </.link>
            </li>
          </ul>
        </section>
        <section
          :if={@conflict_card}
          id="fact-conflict"
          class="mt-4 grid gap-3"
          aria-label="Conflict"
        >
          <ObjectComponents.conflict_sides
            id="fact-conflict"
            conflict={@conflict_card}
            combine={@combining}
            values={[item: @conflict_card.item_id]}
            events={@conflict_events}
            current={@fact.id}
            stack
          />
          <div class="flex flex-wrap items-center justify-end gap-2">
            <ObjectComponents.conflict_actions
              id="fact-conflict"
              conflict={@conflict_card}
              combine={@combining}
              values={[item: @conflict_card.item_id]}
              events={@conflict_events}
            />
          </div>
        </section>

        <section
          :for={node <- live_nodes(@fact)}
          id={"fact-live-#{node.id}"}
          class="mt-4 rounded-lg border border-line bg-canvas px-3 py-2.5"
          aria-label={"#{node.name} on GitHub"}
        >
          <div class="flex min-w-0 flex-wrap items-center justify-between gap-x-2 gap-y-0.5">
            <.lamp kind="live" variant={:text}>Live on GitHub</.lamp>
            <ObjectComponents.ref_after ref={node.live.pr} />
          </div>
          <p class="mt-1 text-body-sm text-ink-2">
            {live_summary(node.live)}
          </p>
          <p :if={node.live.checked_at} class="mt-0.5 text-caption text-graphite">
            Checked {Stamp.at(node.live.checked_at)}.
          </p>
        </section>

        <section :if={@panel[:decision]} class="mt-5 space-y-5 wrap-anywhere">
          <div :for={{label, values} <- @panel.decision.record}>
            <h3 class="text-meta font-semibold text-graphite">{label}</h3>
            <ul class="-mx-2">
              <li :for={{value, href} <- values}>
                <.link
                  :if={href}
                  patch={href}
                  class="flex min-h-(--o-control) items-center gap-2 rounded-md px-2 py-1 text-ink transition-colors duration-(--o-dur-fast) hover:bg-hover max-desk:min-h-(--o-hit)"
                >
                  <span class="min-w-0 flex-1">{value}</span>
                  <.icon name="hero-chevron-right-mini" class="size-4 shrink-0 text-icon" />
                </.link>
                <p :if={!href} class="px-2 py-1">{value}</p>
              </li>
            </ul>
          </div>
          <div class="space-y-1">
            <h3 class="text-meta font-semibold text-graphite">Applies to</h3>
            <p>{@panel.decision.applies}</p>
          </div>
          <div class="space-y-1">
            <h3 class="text-meta font-semibold text-graphite">What depends on this</h3>
            <p :if={@panel.decision.dependents == []} class="text-body-sm text-ink-2">
              No recorded dependencies.
            </p>
            <.link
              :for={{name, href} <- @panel.decision.dependents}
              patch={href}
              class="flex min-h-(--o-hit) items-center underline"
            >
              {name}
            </.link>
          </div>
          <div :if={@panel.decision.reason && !there_note(@fact)} class="space-y-1">
            <h3 class="text-meta font-semibold text-graphite">Why</h3>
            <p>{@panel.decision.reason}</p>
          </div>
        </section>
        <section class="mt-5" aria-labelledby="fact-sources-h">
          <h3
            id="fact-sources-h"
            class="mb-2 flex items-baseline gap-1.5 text-meta font-semibold text-graphite"
          >
            Sources <span class="tabular-nums">{length(@panel.sources)}</span>
          </h3>
          <p :if={@panel.sources == []} class="text-body-sm text-graphite">No sources recorded.</p>
          <ul id="fact-sources" class="flex flex-col gap-2">
            <li
              :for={s <- @panel.sources}
              id={"fact-source-#{s.id}"}
              class="rounded-lg border border-line bg-canvas px-3 py-2.5"
            >
              <div class="flex items-center gap-2">
                <Glyphs.kind_glyph
                  kind={:source}
                  marks={if(s.gone, do: [:gone], else: [])}
                  class="size-3.5"
                />
                <span class="min-w-0 flex-1 truncate text-body-sm font-semibold text-ink">
                  {s.label}
                </span>
                <span class="shrink-0 text-caption text-graphite tabular-nums">{s.at}</span>
                <span
                  :if={s.gone}
                  id={"source-gone-#{s.id}"}
                  class="shrink-0 text-caption font-semibold text-graphite"
                >
                  Source gone
                </span>
                <.link
                  :if={s.href && not s.gone}
                  href={s.href}
                  id={"source-open-#{s.id}"}
                  target="_blank"
                  rel="noopener"
                  class="inline-flex min-h-(--o-control-xs) shrink-0 items-center gap-1 rounded-sm px-2 text-meta font-semibold text-ink-2 hover:bg-hover hover:text-ink"
                >
                  Open <.icon name="hero-arrow-up-right-micro" class="size-3.5" />
                </.link>
              </div>
              <p
                :if={s[:address] && !s.href}
                id={"source-address-#{s.id}"}
                class="mt-1 text-meta wrap-anywhere text-graphite"
              >
                {s.address}
              </p>
              <blockquote
                :if={s.excerpt}
                class="mt-2 border-l-2 border-line-strong pl-2.5 text-body-sm text-ink-2"
              >
                {s.excerpt}
              </blockquote>
            </li>
          </ul>
        </section>

        <section
          :for={node <- account_nodes(@fact)}
          id={"fact-accounts-#{node.id}"}
          class="mt-5"
          aria-labelledby={"fact-accounts-h-#{node.id}"}
        >
          <h3
            id={"fact-accounts-h-#{node.id}"}
            class="mb-1.5 flex items-baseline gap-1.5 text-meta font-semibold text-graphite"
          >
            {node.name}'s accounts <span class="tabular-nums">{length(node.accounts)}</span>
          </h3>
          <ul class="flex flex-col gap-1">
            <li
              :for={account <- node.accounts}
              class="flex min-w-0 items-center gap-2 px-2 text-body-sm text-ink"
            >
              <span class="shrink-0">{account.system}</span>
              <span class="min-w-0 truncate"><ObjectComponents.ref_after ref={account.id} /></span>
            </li>
          </ul>
        </section>

        <section
          :if={@panel.links != []}
          id="fact-links"
          class="mt-5"
          aria-labelledby="fact-links-h"
        >
          <h3 id="fact-links-h" class="mb-1.5 text-meta font-semibold text-graphite">
            Links
            <span class="tabular-nums">
              {Enum.sum_by(@panel.links, &Map.get(&1, :count, 1))}
            </span>
          </h3>
          <ul class="flex flex-col">
            <li :for={link <- @panel.links}>
              <%= if link[:href] do %>
                <.link
                  patch={link.href}
                  class="flex min-h-(--o-control) items-center gap-2 rounded-md px-2 text-body-sm text-ink hover:bg-hover max-desk:min-h-(--o-hit)"
                >
                  <Glyphs.kind_glyph kind={link.glyph} class="size-3.5" />
                  <span class="min-w-0 flex-1 truncate">{link.label}</span>
                  <span class="shrink-0 text-caption text-graphite">{link.predicate}</span>
                </.link>
              <% else %>
                <span class="flex min-h-(--o-control) items-center gap-2 px-2 text-body-sm text-graphite">
                  <Glyphs.kind_glyph kind={link.glyph} class="size-3.5" />
                  {link.label}
                </span>
              <% end %>
            </li>
          </ul>
        </section>

        <details :if={@panel[:map_nodes] not in [nil, []]} open={!@panel[:decision]}>
          <summary class="cursor-pointer py-3 text-meta font-semibold">Direct links</summary>
          <.one_hop_map
            center={@panel.map_center}
            nodes={@panel.map_nodes}
          />
        </details>
        <div :if={!@readonly} id="fact-history" class="mt-5">
          <details
            id={"fact-history-#{@fact.ref}"}
            phx-mounted={JS.ignore_attributes("open")}
            class="group/h"
          >
            <summary class="flex min-h-(--o-control) cursor-pointer list-none items-center gap-1.5 text-meta font-semibold text-graphite [&::-webkit-details-marker]:hidden">
              <.icon
                name="hero-chevron-right-mini"
                class="size-4 transition-transform duration-(--o-dur-quick) group-open/h:rotate-90"
              /> History
              <span :if={is_list(@panel.history)} class="tabular-nums">{length(@panel.history)}</span>
            </summary>
            <p
              :if={is_nil(@panel.history)}
              id="fact-history-loading"
              role="status"
              class="flex items-center gap-2 text-body-sm text-graphite"
            >
              <.spinner size="sm" /> Loading history
            </p>
            <.failure :if={is_map(@panel.history)} id="fact-history-failure" failure={@panel.history}>
              Could not load history.
              <:retry>
                <.button
                  id="retry-fact-history"
                  type="button"
                  size="sm"
                  phx-click="retry-fact-history"
                >
                  Retry
                </.button>
              </:retry>
            </.failure>
            <ol
              :if={is_list(@panel.history)}
              class="mt-1 flex flex-col gap-2 border-l border-line pl-3"
            >
              <li :for={entry <- @panel.history} class="text-body-sm">
                <span class="text-caption text-graphite tabular-nums">{entry.at}</span>
                <span class="ml-1 font-semibold text-ink" data-who>{entry.who}</span>
                <span class="block text-ink-2">{entry.what}</span>
              </li>
            </ol>
          </details>
        </div>
      </div>

      <footer
        :if={@memory}
        id="fact-memory"
        class="shrink-0 border-t border-line bg-raised px-4 pt-3 pb-safe-sheet desk:pb-3"
      >
        <.button navigate={@memory} id="fact-open-memory" intent={:secondary}>Open in Memory</.button>
      </footer>
      <footer
        :if={(!@readonly or @acts != nil) and (@correct? or @confirm? or @override? or @retract?)}
        id="fact-actions"
        class="grid shrink-0 auto-cols-fr grid-flow-col gap-2 border-t border-line bg-raised px-4 pt-3 pb-safe-sheet max-desk:rounded-none desk:rounded-b-xl desk:pb-3"
      >
        <%= if @correcting do %>
          <.button
            id="correct-cancel"
            intent={:tertiary}
            type="button"
            phx-click="cancel-correct"
            phx-target={@target}
          >
            Cancel
          </.button>
          <.button
            id="correct-save"
            type="submit"
            form="correct-form"
          >
            {if @fact.predicate == "agreement", do: "Save change", else: "Save correction"}
          </.button>
        <% else %>
          <.button
            :if={@confirm?}
            id="fact-confirm"
            phx-click="confirm"
            phx-target={@target}
            phx-value-ref={@fact.ref}
          >
            <.icon name="hero-check-mini" class="size-4" /> Confirm
          </.button>
          <.button
            :if={@correct?}
            id="fact-correct"
            intent={:tertiary}
            phx-click="correct"
            phx-target={@target}
            phx-value-ref={@fact.ref}
          >
            <.icon name="hero-pencil-mini" class="size-4" /> {if @fact.predicate == "agreement",
              do: "Change",
              else: "Correct"}
          </.button>
          <.button
            :if={@override?}
            id="fact-override"
            intent={:tertiary}
            phx-click="override"
            phx-value-ref={@fact.ref}
          >
            <.icon name="hero-arrow-uturn-left-mini" class="size-4" /> Override
          </.button>
          <.button
            :if={@retract?}
            id="fact-retract"
            intent={:tertiary}
            phx-click="retract"
            phx-target={@target}
            phx-value-ref={@fact.ref}
          >
            {if @fact.predicate == "agreement", do: "Retire", else: "Retract"}
          </.button>
        <% end %>
      </footer>
    </.sheet>
    """
  end

  @doc "A fact's qualifiers as `{key, label, value}`, in the order the keys are listed."
  @spec qualifier_rows(map()) :: [{String.t(), String.t(), String.t()}]
  def qualifier_rows(%{qualifiers: %{} = qualifiers}) do
    for key <- Qualifiers.keys(), value = qualifiers[key], is_binary(value) do
      {key, key |> Qualifiers.label() |> String.capitalize(), format_qualifier_value(key, value)}
    end
  end

  def qualifier_rows(_fact), do: []

  defp format_qualifier_value("role", value), do: String.capitalize(value)
  defp format_qualifier_value(_key, value), do: value

  # The pull requests a fact links that Ontic watches, subject first.
  defp live_nodes(fact) do
    for %Node{live: %{}} = node <- [Map.get(fact, :subject), Map.get(fact, :object_node)],
        uniq: true,
        do: node
  end

  # The people a fact links that have linked accounts, subject first.
  defp account_nodes(fact) do
    for %Node{accounts: [_ | _]} = node <- [Map.get(fact, :subject), Map.get(fact, :object_node)],
        uniq: true,
        do: node
  end

  defp live_summary(%{state: :open, summary: ""}), do: "Open, with no checks or reviews yet."
  defp live_summary(%{state: :open, summary: summary}), do: "Open. " <> summary
  defp live_summary(%{summary: summary}), do: summary

  @doc "Why a fact stopped being read, as one word, or nil while it is read."
  @spec ended_label(map()) :: String.t() | nil
  def ended_label(%{end_reason: :retracted}), do: "Retracted"
  def ended_label(%{end_reason: :merged}), do: "Merged"
  def ended_label(%{end_reason: :put_away}), do: "Put away"
  def ended_label(%{retired_at: %DateTime{}}), do: "Corrected"
  def ended_label(_fact), do: nil

  defp review_kind(%Fact{retired_at: %DateTime{}}), do: "quiet"
  defp review_kind(%Fact{status: :replaced, end_reason: :merged}), do: "quiet"
  defp review_kind(%Fact{agent_changed: true, review: :unreviewed}), do: "turn"
  defp review_kind(%Fact{review: :unreviewed}), do: "quiet"
  defp review_kind(%Fact{}), do: "done"

  attr :center, :map, required: true
  attr :nodes, :list, required: true

  def one_hop_map(assigns) do
    nodes = Enum.take(assigns.nodes, 12)
    rows = div(length(nodes) + 1, 2)
    height = 72 + rows * 56

    positions =
      nodes
      |> Enum.with_index()
      |> Enum.map(fn {node, index} ->
        {node, if(rem(index, 2) == 0, do: 8, else: 176), 72 + div(index, 2) * 56}
      end)

    assigns = assign(assigns, height: height, positions: positions)

    ~H"""
    <svg
      id="one-hop-map"
      viewBox={"0 0 336 #{@height}"}
      role="group"
      aria-label={"Direct links for #{@center.label}"}
      class="my-2 w-full overflow-visible rounded-lg border border-line bg-raised"
    >
      <g aria-hidden="true" class="stroke-edge">
        <line x1="168" y1="56" x2="168" y2={@height - 32} />
        <line
          :for={{_node, x, y} <- @positions}
          x1="168"
          y1={y + 24}
          x2={if(x < 168, do: x + 152, else: x)}
          y2={y + 24}
        />
      </g>
      <g data-map-center transform="translate(56 8)" aria-label={@center.label}>
        <.map_node node={@center} width={224} tone={:center} />
      </g>
      <%= for {node, x, y} <- @positions do %>
        <%= if node[:fold] do %>
          <g
            data-map-node
            data-fold={node.fold}
            aria-label={node.fold <> ", folded"}
            transform={"translate(#{x} #{y})"}
          >
            <.map_node
              node={%{node | label: Integer.to_string(node.count) <> " " <> node.fold}}
              width={152}
              tone={:fold}
            />
          </g>
        <% else %>
          <g transform={"translate(#{x} #{y})"}>
            <.link patch={node.href} data-map-node aria-label={node.label} class="group outline-none">
              <.map_node node={node} width={152} tone={:link} />
            </.link>
          </g>
        <% end %>
      <% end %>
    </svg>
    """
  end

  attr :node, :map, required: true
  attr :width, :integer, required: true
  attr :tone, :atom, required: true

  defp map_node(assigns) do
    ~H"""
    <title>{@node.label}</title>
    <rect
      width={@width}
      height="48"
      rx={if(@tone == :fold, do: 24, else: 8)}
      class={[
        "stroke-edge",
        @tone == :center && "fill-shelf stroke-ink",
        @tone == :fold && "fill-well",
        @tone == :link &&
          "fill-raised group-hover:fill-shelf group-focus-visible:stroke-focus group-focus-visible:stroke-2"
      ]}
    />
    <foreignObject width={@width} height="48" class="pointer-events-none" aria-hidden="true">
      <div class="flex h-full items-center gap-2 px-2.5">
        <Glyphs.kind_glyph kind={@node.glyph} class="size-4" />
        <span class={[
          "line-clamp-2 min-w-0 text-body-sm leading-tight",
          @tone == :center && "font-semibold text-ink",
          @tone == :link && "text-ink",
          @tone == :fold && "text-graphite"
        ]}>
          {@node.label}
        </span>
      </div>
    </foreignObject>
    """
  end

  @doc """
  Whether Confirm applies: a standing fact outside a conflict that is
  unreviewed, or whose premise changed since they confirmed it.
  """
  @spec confirm?(map()) :: boolean()
  def confirm?(%{fact: fact, conflict: conflict}),
    do:
      (fact.review == :unreviewed or needs_review?(fact)) and is_nil(fact.retired_at) and
        fact.status != :replaced and is_nil(conflict)

  defp premise_note([_, _ | _] = premises),
    do: "#{length(premises)} facts this depends on changed. Check that this still holds."

  defp premise_note(_premises),
    do: "A fact this depends on changed. Check that this still holds."

  @doc "What happened to a premise that no longer stands, in a word or two."
  @spec premise_change(map()) :: String.t()
  def premise_change(%{end_reason: :retracted}), do: "Retracted"
  def premise_change(%{end_reason: :merged}), do: "Merged"
  def premise_change(%{end_reason: :conflict_lost}), do: "Lost a conflict"
  def premise_change(%{end_reason: :overridden}), do: "Overridden"
  def premise_change(%{end_reason: :combined}), do: "Combined"
  def premise_change(%{retired_at: %DateTime{}}), do: "Corrected"
  def premise_change(_fact), do: "Replaced"

  # Something from a linked machine waits on it, or a fact it was derived from changed.
  defp review_why(%{there: %{what: "ended"}}), do: "Ended elsewhere"
  defp review_why(%{there: %{what: "changed"}}), do: "Changed elsewhere"
  defp review_why(%{there: %{what: "replaces"}}), do: "Would replace yours"
  defp review_why(_fact), do: "Premise changed"

  defp there_note(%{there: %{what: "ended", machine: machine}}),
    do:
      "This ended on #{machine}. You confirmed it here, so it goes on until you decide. Confirm keeps it."

  defp there_note(%{there: %{what: "changed", machine: machine}}),
    do:
      "Its dates or qualifiers changed on #{machine}. You confirmed it as it is here, so it stays so until you decide. Confirm keeps it."

  defp there_note(%{there: %{what: "replaces"}}),
    do:
      "This came from a linked machine and would replace a decision you confirmed here. That decision counts until you confirm this."

  defp there_note(_fact), do: nil

  @doc "What waits on a fact (`Ontic.Ontology.Sync.Said`), as a linked machine sent it, or nil."
  @spec there(term()) :: %{what: String.t(), machine: String.t() | nil} | nil
  def there(%{"what" => "replaces"}), do: %{what: "replaces", machine: nil}

  def there(%{"what" => what, "machine" => "" <> machine}) when what in ["ended", "changed"],
    do: %{what: what, machine: String.slice(machine, 0, 200)}

  def there(_json), do: nil

  @doc """
  Whether a fact waits on their review because a fact it was derived from changed, or because
  something from a linked machine waits on it.
  """
  @spec needs_review?(map()) :: boolean()
  def needs_review?(fact), do: Map.get(fact, :needs_review, false) == true

  @doc """
  Whether Retract applies: a fact agents still read, except one a merge
  folded into another, whose value lives on in that fact.
  """
  @spec retract?(map()) :: boolean()
  def retract?(%Fact{predicate: "agreement"} = fact), do: Fact.standing?(fact)
  def retract?(fact), do: is_nil(fact.retired_at) and fact.end_reason != :merged

  @doc "Whether Override applies: a standing fact an agent changed after the owner confirmed it."
  @spec override?(map()) :: boolean()
  def override?(%{fact: fact}),
    do:
      fact.agent_changed and fact.review == :unreviewed and is_nil(fact.retired_at) and
        fact.status != :replaced

  @doc """
  The toast a fact action raises, with Undo on the safe tokens. A page
  renders it in the shell's #toasts through Layouts.app's toast slot, so it
  stacks with the flash.
  """
  attr :toast, :map, default: nil

  def fact_toast(assigns) do
    ~H"""
    <.toast
      :if={@toast}
      id="fact-toast"
      undo={
        cond do
          @toast[:undo_fact_id] -> "undo-authored-fact"
          @toast[:change_id] -> "undo"
          true -> nil
        end
      }
      undo_value={
        if @toast[:undo_fact_id],
          do: %{fact_id: @toast.undo_fact_id},
          else: %{change: @toast[:change_id]}
      }
      dismiss="dismiss-toast"
    >
      {@toast.text}
    </.toast>
    """
  end
end
