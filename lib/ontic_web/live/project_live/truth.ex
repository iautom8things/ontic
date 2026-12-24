defmodule OnticWeb.ProjectLive.Truth do
  @moduledoc "Project facts at a recorded time, and how they differ from today."
  use OnticWeb, :html
  import OnticWeb.FactComponents
  import OnticWeb.ShellComponents, only: [badge: 1]
  alias Ontic.{Ontology, Stamp}
  alias OnticWeb.ProjectLive.Facts

  alias Ontic.Ontology.Resolver

  def decisions(project, view, search, labels) do
    group =
      case view do
        "attention" -> :attention
        "history" -> :history
        _ -> :current
      end

    query = String.downcase(String.trim(search))
    agreements = Resolver.agreements(project)
    facts = Map.fetch!(agreements, group)

    rows =
      for f <- facts,
          String.contains?(String.downcase(Facts.decision_statement(f, labels)), query),
          do: {f, Facts.decision_mark(f)}

    %{
      impact: nil,
      peers: Ontic.Ontology.TruthRevision.pending(project),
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

  def load(project, date, changes?, labels) do
    date = if is_binary(date), do: date

    at =
      case Date.from_iso8601(date || "") do
        {:ok, day} -> DateTime.new!(day, ~T[23:59:59.999999], "Etc/UTC")
        _ -> nil
      end

    past = Ontology.project_truth(project, at)
    now = if changes? and at != nil, do: Ontology.project_truth(project, nil)
    rows = if now, do: diff(past, now), else: Enum.map(past, &{&1, nil})

    form =
      to_form(%{"date" => date || Date.to_iso8601(Date.add(Date.utc_today(), -1))}, as: :truth)

    %{
      form: form,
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
        <.segmented
          id="decision-filter"
          name="filter"
          label="Decisions"
          value={@truth.filter}
          wrap
          on_pick="decision-filter"
          options={[
            %{value: "current", label: "Current"},
            %{value: "attention", label: "Needs attention"},
            %{value: "history", label: "History"}
          ]}
        />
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
      <details id="decision-records" open={not is_nil(@truth.at)} class="group">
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
            <h2 class="mt-4 text-body font-semibold">Truth Health today</h2>
            <div class="mt-1">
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
          </section>
          <section :if={!@panel} class="min-w-0">
            <h2 class="text-body font-semibold">Direct links</h2>
            <.one_hop_map
              :if={@links != []}
              center={%{label: @project.name, glyph: :project}}
              nodes={@links}
            />
            <.empty_state :if={@links == []} id="truth-no-links" icon="hero-share">
              Link a person or decision to see it here.
            </.empty_state>
          </section>
        </div>
      </details>
      <section>
        <h2 class="text-body font-semibold">
          {cond do
            @truth.at && @truth.changes? ->
              "Changes since " <> Stamp.date(DateTime.to_date(@truth.at))

            @truth.at ->
              "Facts as of " <> Stamp.date(DateTime.to_date(@truth.at))

            true ->
              case @truth.filter do
                "attention" -> "Needs attention"
                "history" -> "Decision history"
                _ -> "Current decisions"
              end
          end}
        </h2>
        <p :if={@truth.at && @truth.capped?} class="text-meta text-graphite">
          Each view covers the latest {Ontology.truth_limit()} facts. Older changes may fall outside this range.
        </p>
        <.empty_state :if={@truth.empty?} id="truth-empty" icon="hero-clock">
          {if @truth.changes?,
            do: "No changes since then. Try an earlier date.",
            else: "No matching decisions. Try another search or filter."}
        </.empty_state>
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
      <section :if={is_nil(@truth.at)} id="decision-impact" class="space-y-2 wrap-anywhere">
        <p :for={message <- @truth.peers} class="text-meta text-ink-2">{message}</p>
        <.button
          :for={{ref, name} <- @truth.revisions}
          id={"impact-" <> ref}
          intent={:secondary}
          size="sm"
          phx-click="scan-impact"
          phx-value-ref={ref}
          disabled={@truth.impact == :loading}
        >
          Check impact of {name}
        </.button>
        <div aria-live="polite" class="space-y-2">
          <p :if={@truth.impact == :loading}>Checking decisions and sources…</p>
          <.refusal :if={@truth.impact == :stale} id="impact-stale">
            Reload the current decisions and try again.
          </.refusal>
          <%= if is_map(@truth.impact) do %>
            <h3 class="text-body font-semibold">Will change</h3>
            <p :if={@truth.impact.will == []}>No verified changes.</p>
            <p :for={binding <- @truth.impact.will}>{binding}</p>
            <h3 class="text-body font-semibold">May need updating</h3>
            <p :if={@truth.impact.may == []}>No conflicting passages found.</p>
            <p :if={@truth.impact.may != []}>{@truth.impact.reason}</p>
            <div :for={{source, line, passage} <- @truth.impact.may}>
              <p class="text-meta text-ink-2">{source}:{line}</p>
              <blockquote class="whitespace-pre-wrap">{passage}</blockquote>
            </div>
            <h3 class="text-body font-semibold">Could not check</h3>
            <p :if={@truth.impact.missing == []}>All selected sources were available.</p>
            <p :for={source <- @truth.impact.missing}>{source}</p>
          <% end %>
        </div>
      </section>
    </div>
    """
  end
end
