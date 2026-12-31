defmodule OnticWeb.ProjectLive.Truth do
  @moduledoc """
  Project facts at a recorded time, and how they differ from today. The parts that a project on a
  linked machine has too (ontic.web.project.req.linked_truth) are `compare/1`, `health/1`,
  `filter/1`,
  `impact/1` and `heading/1`.
  """
  use OnticWeb, :html
  import OnticWeb.FactComponents
  import OnticWeb.ShellComponents, only: [badge: 1]
  alias Ontic.{Ontology, Stamp}
  alias OnticWeb.ProjectLive.Facts

  alias Ontic.Ontology.Resolver

  @doc """
  The decisions of `project` that `view` lists, each with why it needs attention or what replaced
  it. `only` is the one domain of a link, for what such a link may see.
  """
  def decisions(project, view, search, labels, only \\ nil) do
    group =
      case view do
        "attention" -> :attention
        "history" -> :history
        _ -> :current
      end

    query = String.downcase(String.trim(search))
    agreements = Resolver.agreements(project, only)
    facts = Map.fetch!(agreements, group)

    rows =
      for f <- facts,
          String.contains?(String.downcase(Facts.decision_statement(f, labels)), query),
          do: {f, Facts.decision_mark(f)}

    %{
      impact: nil,
      revisions:
        for(
          {ref, {_, fact}} <- Ontic.Ontology.ImpactScan.changes(agreements),
          do: {ref, fact.subject.name}
        ),
      rows: rows,
      empty?: rows == [],
      filter: Atom.to_string(group),
      search_form: to_form(%{"q" => search}, as: :decisions)
    }
  end

  @doc "The end of the day `date`, or nil when it names none."
  @spec at(term()) :: DateTime.t() | nil
  def at(date) do
    case Date.from_iso8601(if is_binary(date), do: date, else: "") do
      {:ok, day} -> DateTime.new!(day, ~T[23:59:59.999999], "Etc/UTC")
      _ -> nil
    end
  end

  @doc "The date field of `compare/1`, yesterday when `date` is nil."
  @spec date_form(String.t() | nil) :: Phoenix.HTML.Form.t()
  def date_form(date),
    do: to_form(%{"date" => date || Date.to_iso8601(Date.add(Date.utc_today(), -1))}, as: :truth)

  @doc """
  The facts of `project` at the end of `date`, or now. `only` is the one domain of a link, for
  what such a link may see.
  """
  def load(project, date, changes?, labels, only \\ nil) do
    date = if is_binary(date), do: date
    at = at(date)
    past = Ontology.project_truth(project, at, only)
    now = if changes? and at != nil, do: Ontology.project_truth(project, nil, only)
    rows = if now, do: diff(past, now), else: Enum.map(past, &{&1, nil})

    %{
      form: date_form(date),
      at: at,
      rows: rows,
      empty?: rows == [],
      capped?:
        length(past) == Ontology.truth_limit() or length(now || []) == Ontology.truth_limit(),
      changes?: changes? and not is_nil(at),
      brief: brief(past, labels)
    }
  end

  @doc "Compare two newest-first windows without reporting facts pushed off the page as removed."
  def diff(past, now) do
    before = Map.new(past, &{&1.ref, &1})
    after_by_ref = Map.new(now, &{&1.ref, &1})

    changed =
      for f <- now,
          other <- [before[f.ref]],
          label = change_label(other, f, past),
          do: {f, label}

    removed =
      for f <- past,
          not Map.has_key?(after_by_ref, f.ref),
          covered?(f, now),
          do: {f, "No longer current"}

    changed ++ removed
  end

  defp change_label(nil, fact, past), do: if(covered?(fact, past), do: "Added")
  defp change_label(old, fact, _) when old.status != fact.status, do: "Status changed"
  defp change_label(old, fact, _) when old.review != fact.review, do: "Review changed"
  defp change_label(_, _, _), do: nil

  # A row outside the other snapshot's window may still be standing.
  defp covered?(fact, rows) do
    length(rows) < Ontology.truth_limit() or
      case DateTime.compare(fact.inserted_at, List.last(rows).inserted_at) do
        :eq -> fact.ref <= List.last(rows).ref
        order -> order == :gt
      end
  end

  defp brief(facts, labels) do
    facts
    |> Enum.filter(&(&1.review == :confirmed and &1.status == :current and not &1.needs_review))
    |> Enum.sort_by(fn fact ->
      {fact.predicate != "status", fact.subject.kind_key != "decision"}
    end)
    |> Enum.take(3)
    |> Enum.map(fn fact ->
      line = Facts.statement(fact, labels)
      {if(String.length(line) > 90, do: String.slice(line, 0, 89) <> "…", else: line), fact.ref}
    end)
  end

  defp copy(brief, agent?) do
    Enum.map_join(brief, "\n", fn {text, ref} ->
      if agent?, do: "#{text} [[#{ref}]]", else: text
    end)
  end

  @doc "An entry of `Ontic.Ontology.neighbors/2` in words, with the kind of its thing."
  @spec link(map(), map()) :: map()
  def link(%{fold: kind, count: n}, _labels),
    do: %{
      label: "#{n} #{kind_words(kind, n)}, not listed",
      kind: to_string(kind),
      predicate: nil,
      fold: kind_words(kind, 2),
      count: n
    }

  def link(%{node: node, predicate: predicate}, labels),
    do: %{
      label: node.name,
      kind: node.kind_key,
      predicate: Map.get(labels, predicate, predicate)
    }

  # A folded kind as words after its count: "14 people", "3 pull requests", "2 other links".
  defp kind_words(:other, 1), do: "other link"
  defp kind_words(:other, _n), do: "other links"

  defp kind_words(kind, n) do
    words = kind |> to_string() |> String.replace("_", " ")

    cond do
      n == 1 -> words
      words == "person" -> "people"
      true -> words <> "s"
    end
  end

  def tab(assigns) do
    ~H"""
    <div id="project-truth" class="space-y-5">
      <.form
        for={@truth.search_form}
        id="decision-search"
        phx-change="decision-search"
        phx-submit="decision-search"
      >
        <.input
          type="search"
          field={@truth.search_form[:q]}
          label="Search decisions"
          phx-debounce="200"
        />
      </.form>
      <div class="flex flex-wrap items-center justify-between gap-2">
        <.filter value={@truth.filter} />
        <.button
          id="truth-add-decision"
          intent={:secondary}
          size="sm"
          phx-click="open-author"
          phx-value-mode="decision"
        >
          <.icon name="hero-plus-mini" class="size-4" /> Add decision
        </.button>
      </div>
      <.compare truth={@truth} base={@base} name={@project.name} links={!@panel && @links}>
        <.health stats={@stats} base={@base} />
      </.compare>
      <section>
        <.heading truth={@truth} />
        <.row_menus id="truth-menus" rows="#truth-rows > [id^=fact-row-]">
          <div id="truth-rows" phx-update="stream" data-rows>
            <.fact_row
              :for={{_id, row} <- @rows}
              fact={row.fact}
              statement={row.statement}
              glyph={row.glyph}
              sub={row.sub}
              href={row.href}
              open={row.fact.ref == @ref}
            />
          </div>
        </.row_menus>
      </section>
      <.impact :if={is_nil(@truth.at)} revisions={@truth.revisions} impact={@truth.impact} />
    </div>
    """
  end

  attr :revisions, :list, required: true, doc: "the changed decisions, as {ref, name}"
  attr :impact, :any, required: true, doc: "nil, :loading, :stale, a report, or why there is none"

  @doc "What a changed decision affects, once the owner asks for one."
  def impact(assigns) do
    ~H"""
    <section id="decision-impact" class="space-y-2 wrap-anywhere">
      <.button
        :for={{ref, name} <- @revisions}
        id={"impact-" <> ref}
        intent={:secondary}
        size="sm"
        phx-click="scan-impact"
        phx-value-ref={ref}
        disabled={@impact == :loading}
      >
        Check impact of {name}
      </.button>
      <div aria-live="polite" class="space-y-2">
        <p :if={@impact == :loading}>Checking decisions and sources…</p>
        <.refusal :if={@impact == :stale} id="impact-stale">
          Reload the current decisions and try again.
        </.refusal>
        <.refusal :if={is_binary(@impact)} id="impact-silent">{@impact}</.refusal>
        <%= if is_map(@impact) do %>
          <h3 class="text-body font-semibold">Will change</h3>
          <p :if={@impact.will == []}>No verified changes.</p>
          <p :for={binding <- @impact.will}>{binding}</p>
          <h3 class="text-body font-semibold">May need updating</h3>
          <p :if={@impact.may == []}>No conflicting passages found.</p>
          <p :if={@impact.may != []}>{@impact.reason}</p>
          <div :for={{source, line, passage} <- @impact.may}>
            <p class="text-meta text-ink-2">{source}:{line}</p>
            <blockquote class="whitespace-pre-wrap">{passage}</blockquote>
          </div>
          <h3 class="text-body font-semibold">Could not check</h3>
          <p :if={@impact.missing == []}>All selected sources were available.</p>
          <p :for={source <- @impact.missing}>{source}</p>
        <% end %>
      </div>
    </section>
    """
  end

  attr :value, :string, required: true

  @doc "Which decisions the tab lists."
  def filter(assigns) do
    ~H"""
    <.segmented
      id="decision-filter"
      name="filter"
      label="Decisions"
      value={@value}
      wrap
      on_pick="decision-filter"
      options={[
        %{value: "current", label: "Current"},
        %{value: "attention", label: "Needs attention"},
        %{value: "history", label: "History"}
      ]}
    />
    """
  end

  attr :stats, :map, required: true
  attr :base, :string, required: true, doc: "the project's page"

  @doc "Truth Health: how many facts wait for what, each count leading to its facts."
  def health(assigns) do
    ~H"""
    <h2 class="mt-4 text-body font-semibold">Truth Health today</h2>
    <div id="truth-health" class="mt-1">
      <div :for={
        {key, label} <- [
          {"conflict", "Resolve conflicts"},
          {"changed", "Check edits"},
          {"unreviewed", "Review facts"},
          {"gone", "Check missing sources"}
        ]
      }>
        <.button
          :if={@stats[key] > 0}
          patch={@base <> "?review=" <> key}
          intent={:tertiary}
          size="sm"
        >
          {label}
          <.badge>{@stats[key]}</.badge>
        </.button>
        <p :if={@stats[key] == 0} class="flex items-center gap-2 py-1 text-meta text-ink-2">
          <.icon name="hero-check-mini" class="size-4" />{label}
        </p>
      </div>
    </div>
    """
  end

  attr :truth, :map, required: true, doc: "its `form`, `at` and `brief`"
  attr :base, :string, required: true, doc: "the project's page"
  attr :name, :string, required: true
  attr :links, :any, required: true, doc: "what the map shows, or false for no map"
  attr :rest, :global
  slot :inner_block, doc: "what stands below the brief"

  @doc "The date to look at or compare with, the brief and the map of the direct links."
  def compare(assigns) do
    ~H"""
    <details id="decision-records" open={not is_nil(@truth.at)} class="group" {@rest}>
      <summary class="cursor-pointer py-3 text-meta font-semibold text-ink-2">
        Compare dates and review sources
      </summary>
      <.form
        for={@truth.form}
        id="truth-date"
        phx-submit="truth-date"
        class="flex flex-wrap items-end gap-2"
      >
        <.input
          field={@truth.form[:date]}
          type="date"
          label="As of (end of day UTC)"
          required
          max={Date.to_iso8601(Date.utc_today())}
        />
        <.button id="truth-as-of" intent={:secondary} name="view" value="past">Show facts</.button>
        <.button id="truth-changes" intent={:tertiary} name="view" value="changes">
          What changed?
        </.button>
        <.button :if={@truth.at} id="truth-now" patch={@base <> "?tab=truth"} intent={:tertiary}>
          Back to now
        </.button>
      </.form>
      <div class="grid gap-5 desk:grid-cols-2">
        <section class="min-w-0">
          <h2 class="text-body font-semibold">10-second brief</h2>
          <.empty_state :if={@truth.brief == []} id="truth-no-brief" icon="hero-document-text">
            Confirm a fact to include it in the brief.
          </.empty_state>
          <div :if={@truth.brief != []} class="mt-2 space-y-2">
            <p class="whitespace-pre-line wrap-anywhere text-ink-2">{copy(@truth.brief, false)}</p>
            <div class="flex flex-wrap gap-1">
              <.button
                :for={
                  {key, label} <- [
                    {"engineer", "Brief a new engineer"},
                    {"agent", "Brief an agent"}
                  ]
                }
                id={"brief-" <> key}
                intent={:tertiary}
                size="sm"
                data-copy={copy(@truth.brief, key == "agent")}
              >
                <.icon name="hero-document-duplicate-mini" class="size-4" />
                <span data-copy-label>{label}</span>
              </.button>
            </div>
          </div>
          {render_slot(@inner_block)}
        </section>
        <section :if={@links} class="min-w-0">
          <h2 class="text-body font-semibold">Direct links</h2>
          <.one_hop_map
            :if={@links != []}
            center={%{label: @name, glyph: :project}}
            nodes={@links}
          />
          <.empty_state :if={@links == []} id="truth-no-links" icon="hero-share">
            Link a person or decision to see it here.
          </.empty_state>
        </section>
      </div>
    </details>
    """
  end

  attr :truth, :map, required: true

  @doc "What the list below it holds, and why it holds nothing."
  def heading(assigns) do
    ~H"""
    <h2 class="text-body font-semibold">
      {cond do
        @truth.at && @truth.changes? ->
          "Changes since " <> Stamp.date(DateTime.to_date(@truth.at))

        @truth.at ->
          "Facts as of " <> Stamp.date(DateTime.to_date(@truth.at))

        true ->
          case @truth[:filter] do
            "attention" -> "Needs attention"
            "history" -> "Decision history"
            _ -> "Current decisions"
          end
      end}
    </h2>
    <p :if={@truth.at && @truth.capped?} class="text-meta text-graphite">
      Each view covers the latest {Ontology.truth_limit()} facts. Older changes may fall outside this range.
    </p>
    <.empty_state :if={@truth.empty?} id="truth-empty" icon={Ontic.Icons.of(:time, :outline)}>
      {cond do
        @truth.changes? -> "No changes since then. Try an earlier date."
        @truth.at -> "No facts on that day yet. Try a later date."
        true -> "No matching decisions. Try another search or filter."
      end}
    </.empty_state>
    """
  end
end
