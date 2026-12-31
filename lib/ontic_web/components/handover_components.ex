defmodule OnticWeb.HandoverComponents do
  @moduledoc """
  The pieces of the Handover tab (ontic.handover) that
  OnticWeb.ProjectLive.Handover puts together: the step shell with its
  number, title, anchor and text lamp, the source list, the Backfill row's
  lines, the Digest row, the missed-question form and the digest toast.

  A step is in one of four states. One that needs the owner is raised and
  reads "Your call"; one that runs reads "Running <elapsed>", or "Queued
  behind <project>" while its run waits for a slot; a done step
  folds to one line with its receipt and Show; a step that cannot start yet
  has a dashed border and says what it waits for. The row a followed item
  names (?item=) carries data-target, and the shared Reveal hook
  (`Surfaces.reveal/1`) brings it into view under the tabs, focuses it and
  flashes it once.
  """
  use OnticWeb, :html

  import OnticWeb.ShellComponents, only: [badge: 1, lamp: 1]

  alias Ontic.Stamp
  alias OnticWeb.ProjectComponents

  ## Steps

  @doc """
  One step of the tab. `state` is :call (needs the owner), :active, :done,
  :waiting or :held (its inputs wait in a queued backfill, so it folds
  like a done step but keeps its number). A done or held step folds its
  body under the receipt until Show.
  """
  attr :id, :string, required: true
  attr :n, :integer, required: true
  attr :title, :string, required: true
  attr :state, :atom, required: true, values: [:call, :active, :done, :waiting, :held]
  attr :target, :boolean, default: false
  slot :lamp, required: true
  slot :receipt, doc: "the one line a done step folds to"
  slot :inner_block
  slot :foot

  def hs_step(assigns) do
    assigns =
      assign(assigns, :folded, assigns.state in [:done, :held] and assigns.receipt != [])

    ~H"""
    <li
      id={@id}
      data-state={@state}
      data-target={@target}
      class={[
        "scroll-mt-24 rounded-xl border px-4 pt-3.5 outline-none transition-shadow duration-(--o-dur-settle)",
        if(@folded, do: "pb-3", else: "pb-4"),
        case @state do
          :waiting -> "border-dashed border-line-strong bg-canvas"
          :call -> "border-line-strong bg-raised shadow-raise"
          _ -> "border-line bg-raised shadow-hairline"
        end
      ]}
    >
      <div class="flex items-center gap-2.5">
        <span class={[
          "grid size-6 shrink-0 place-items-center rounded-round text-caption font-bold tabular-nums",
          if(@state == :done, do: "bg-live-wash text-live-ink", else: "bg-well text-ink-2")
        ]}>
          <.icon :if={@state == :done} name="hero-check-micro" class="size-3.5" />
          <span :if={@state != :done}>{@n}</span>
        </span>
        <h2 class="min-w-0 flex-1 text-body font-semibold tracking-snug">{@title}</h2>
        {render_slot(@lamp)}
      </div>
      <%= if @folded do %>
        <div class="mt-1.5 flex flex-wrap items-baseline gap-x-3 gap-y-1 pl-8.5">
          <div class="min-w-0 flex-1 text-body-sm text-ink-2">{render_slot(@receipt)}</div>
          <.button
            :if={@inner_block != []}
            id={@id <> "-show"}
            type="button"
            intent={:tertiary}
            size="xs"
            aria-expanded="false"
            aria-controls={@id <> "-body"}
            phx-click={
              JS.toggle(to: "#" <> @id <> "-body")
              |> JS.toggle(to: "#" <> @id <> "-show [data-word]")
              |> JS.toggle_attribute({"aria-expanded", "true", "false"})
            }
          >
            <span data-word>Show</span><span data-word class="hidden">Hide</span>
          </.button>
        </div>
        <div :if={@inner_block != []} id={@id <> "-body"} class="mt-3 hidden pl-8.5">
          {render_slot(@inner_block)}
        </div>
      <% else %>
        <div :if={@inner_block != [] or @receipt != []} class="mt-2 pl-8.5 max-desk:pl-0">
          <div :if={@receipt != []} class="mb-2 text-body-sm text-ink-2">{render_slot(@receipt)}</div>
          {render_slot(@inner_block)}
        </div>
      <% end %>
      <div
        :if={@foot != [] and not @folded}
        class="mt-3 flex flex-wrap items-center gap-2 border-t border-line pt-3 pl-8.5 max-desk:pl-0"
      >
        {render_slot(@foot)}
      </div>
      <.reveal :if={@target} id={@id <> "-target"} target={@id} />
    </li>
    """
  end

  @doc "A step's text lamp: Your call, Done <time>, or a quiet word."
  attr :id, :string, required: true
  attr :lamp, :any, required: true

  def hs_lamp(assigns) do
    ~H"""
    <%= case @lamp do %>
      <% :your_call -> %>
        <.lamp id={@id} kind="turn" variant={:text}>Your call</.lamp>
      <% {:done, label} -> %>
        <.lamp id={@id} kind="done" variant={:text}>Done {label}</.lamp>
      <% {:quiet, word} -> %>
        <.lamp id={@id} kind="quiet" variant={:text}>{word}</.lamp>
    <% end %>
    """
  end

  @doc """
  The Backfill lamp while the run runs: "Running <mm:ss>" from `started_at`
  to `now`, which the page ticks each second, or "Reading <mm:ss>" while
  the start job reads the archive.
  """
  attr :id, :string, default: "hs-backfill-lamp"
  attr :label, :string, default: "Running"
  attr :started_at, DateTime, required: true
  attr :now, DateTime, required: true

  def running_lamp(assigns) do
    ~H"""
    <.lamp id={@id} kind="live" variant={:text}>
      {@label} <span class="tabular-nums">{elapsed(@started_at, @now)}</span>
    </.lamp>
    """
  end

  @doc """
  The Backfill lamp of a running run (`Ontic.Backfill.status/1`): a quiet
  "Queued behind <projects>" while none of its pass's parts has started
  and other projects' backfills hold the slots (`queued_behind`), else
  `running_lamp/1`.
  """
  attr :run, :map, required: true
  attr :now, DateTime, required: true

  def run_lamp(assigns) do
    ~H"""
    <%= case Map.get(@run, :queued_behind, []) do %>
      <% [] -> %>
        <.running_lamp started_at={@run.started_at} now={@now} />
      <% names -> %>
        <.lamp id="hs-backfill-lamp" kind="quiet" variant={:text}>
          Queued behind {and_join(names)}
        </.lamp>
    <% end %>
    """
  end

  @doc "The line under a queued run's lamp: what it waits for, and that it starts on its own."
  attr :run, :map, required: true

  def queued_line(assigns) do
    assigns = assign(assigns, names: Map.get(assigns.run, :queued_behind, []))

    ~H"""
    <p :if={@names != []} id="backfill-queued" class="mb-3 text-body-sm text-ink-2">
      Waiting for a backfill slot while {and_join(@names)} {if(length(@names) == 1,
        do: "finishes its",
        else: "finish their"
      )} current parts. It starts on its own.
    </p>
    """
  end

  @doc """
  A merge no job is working on (`merge_stopped` in `Ontic.Backfill.status/1`),
  with Retry (ontic.backfill.stopped_merge_retries).
  """
  attr :project, :map, required: true
  attr :run, :map, required: true
  attr :there, :string, default: nil

  def merge_failure(assigns) do
    ~H"""
    <.failure
      id="backfill-error"
      there={@there}
      failure={
        %{
          what: "Adding the backfill's facts to #{@project.name}",
          error: merge_stopped_text(),
          at: @run.run.updated_at,
          records: [{"project", @project.slug}, {"backfill run", @run.run.id}],
          modules: ["Ontic.Jobs.Backfill.Merge", "Ontic.Backfill.Merge", "Ontic.Backfill"]
        }
      }
      class="mb-3"
    >
      {merge_stopped_text()}
      <:retry>
        <.button id="retry-merge" size="sm" phx-click="hs-retry-merge">
          <.icon name="hero-arrow-path-mini" class="size-4" /> Retry
        </.button>
      </:retry>
    </.failure>
    """
  end

  defp merge_stopped_text,
    do: "Ontic stopped before it added every fact. Retry picks up where it stopped."

  defp and_join([one]), do: one
  defp and_join(names), do: Enum.join(Enum.drop(names, -1), ", ") <> " and " <> List.last(names)

  @doc ~s(The time from `from` to `now` as "12:04", or "1:02:04" past an hour.)
  @spec elapsed(DateTime.t(), DateTime.t()) :: String.t()
  def elapsed(from, now) do
    s = max(DateTime.diff(now, from, :second), 0)
    {h, m, sec} = {div(s, 3600), div(rem(s, 3600), 60), rem(s, 60)}
    two = &String.pad_leading(Integer.to_string(&1), 2, "0")

    if h > 0, do: "#{h}:#{two.(m)}:#{two.(sec)}", else: "#{two.(m)}:#{two.(sec)}"
  end

  ## Sources

  @doc """
  The proposed or approved sources, one line each with kind, name and why.
  A bw source whose job failed on a board off the list says so on its line,
  with Add board and retry. One whose job failed on a path that is not a bw
  board says "No bw board at <path>." and offers no add.
  """
  attr :sources, :list, required: true
  attr :unlisted, :map, default: %{}, doc: "a failed job's chunk id by its board off the list"
  attr :no_board, :any, default: MapSet.new(), doc: "the failed jobs' paths that are no bw board"

  attr :within, :string,
    default: "",
    doc: "what its ids start with where a page draws more than one"

  def source_lines(assigns) do
    ~H"""
    <ul
      id={@within <> "source-lines"}
      class="flex flex-col divide-y divide-line rounded-lg border border-line"
    >
      <li
        :for={{source, i} <- Enum.with_index(@sources)}
        id={@within <> "source-line-#{i}"}
        class="flex items-start gap-3 px-3 py-2.5"
      >
        <.icon name={kind_icon(source["kind"])} class="mt-0.5 size-4 shrink-0 text-icon" />
        <span class="grid min-w-0 flex-1 gap-0.5">
          <span class="text-caption font-semibold tracking-snug text-graphite">
            {kind_label(source["kind"])}
          </span>
          <b class="text-body-sm font-semibold break-all text-ink">{source["name"]}</b>
          <span class="text-meta text-ink-2">{source["reason"]}</span>
          <span
            :if={unlisted_chunk(source, @unlisted)}
            id={"source-unlisted-#{i}"}
            class="mt-1.5 flex flex-wrap items-center gap-x-3 gap-y-1.5 rounded-md bg-stuck-wash px-2.5 py-2"
          >
            <span class="min-w-0 grow basis-48 text-meta text-stuck-ink">
              Not on the board list, so the backfill could not read it.
            </span>
            <.add_board_button
              id={"source-add-board-#{i}"}
              chunk={unlisted_chunk(source, @unlisted)}
            />
          </span>
          <span
            :if={no_board?(source, @no_board)}
            id={"source-no-board-#{i}"}
            class="mt-1.5 rounded-md bg-stuck-wash px-2.5 py-2 text-meta wrap-anywhere text-stuck-ink"
          >
            No bw board at {source_target(source)}.
          </span>
        </span>
      </li>
    </ul>
    """
  end

  defp unlisted_chunk(%{"kind" => "bw"} = source, unlisted),
    do: unlisted[source_target(source)]

  defp unlisted_chunk(_source, _unlisted), do: nil

  defp no_board?(%{"kind" => "bw"} = source, no_board),
    do: MapSet.member?(no_board, source_target(source))

  defp no_board?(_source, _no_board), do: false

  defp source_target(source), do: source["id"] || source["name"]

  @doc "Add board and retry, on a bw source that failed on a board off the list."
  attr :id, :string, required: true
  attr :chunk, :string, required: true

  def add_board_button(assigns) do
    ~H"""
    <.button
      id={@id}
      aria-label="Add board and retry"
      size="sm"
      phx-click="hs-add-board"
      phx-value-chunk={@chunk}
    >
      <.icon name="hero-plus-mini" class="size-4" /> Add board
    </.button>
    """
  end

  @doc "How a source kind reads on its line."
  @spec kind_label(String.t()) :: String.t()
  def kind_label("slack"), do: "Slack channel"
  def kind_label("jira"), do: "Jira filter"
  def kind_label("bw"), do: "bw board"
  def kind_label("artifacts"), do: "Files"
  def kind_label(kind), do: kind

  defp kind_icon("slack"), do: "hero-hashtag-mini"
  defp kind_icon("jira"), do: "hero-funnel-mini"
  defp kind_icon("bw"), do: "hero-rectangle-stack-mini"
  defp kind_icon(_kind), do: "hero-document-text-mini"

  ## Backfill

  @doc """
  The run's lines: one per source with its count rising as jobs land, and
  one per failed job with its reason and Retry. A bw job that failed on a
  board off the list offers Add board and retry instead. One that failed on
  a path that is not a bw board reads "No bw board at <path>." and keeps
  Retry.
  """
  attr :project, :map, required: true
  attr :status, :map, required: true
  attr :unlisted, :map, default: %{}, doc: "a failed job's chunk id by its board off the list"
  attr :no_board, :any, default: MapSet.new(), doc: "the failed jobs' paths that are no bw board"
  attr :failed_at, :map, default: %{}, doc: "a failed chunk's time by chunk id"
  attr :sources, :list, default: [], doc: "the approved list's sources, to name a failed one"
  attr :from, :string, default: nil, doc: "whose conversation the archive holds"
  attr :archive, :string, default: nil, doc: "the archive row's own name, in place of from's"
  attr :there, :string, default: nil, doc: "the linked machine that has the project"

  def backfill_lines(assigns) do
    assigns =
      if assigns.archive, do: assign(assigns, :from, {:named, assigns.archive}), else: assigns

    ~H"""
    <ul id="backfill-sources" class="flex flex-col gap-2.5">
      <li :for={s <- @status.sources} id={"backfill-source-#{s.source}"} class="grid gap-1">
        <div class="flex flex-wrap items-baseline justify-between gap-x-3">
          <b class="text-body-sm font-semibold text-ink">{source_name(s.source, @from)}</b>
          <span id={"backfill-count-#{s.source}"} class="text-meta text-graphite tabular-nums">
            {count_line(s)}
          </span>
        </div>
        <span
          role="progressbar"
          aria-valuemin="0"
          aria-valuemax={s.chunks}
          aria-valuenow={s.done}
          aria-label={source_name(s.source, @from)}
          class="block h-1 overflow-hidden rounded-round bg-well"
        >
          <i
            class="block h-full rounded-round bg-live transition-all duration-(--o-dur-settle)"
            style={"width: #{percent(s.done, s.chunks)}%"}
          >
          </i>
        </span>
      </li>
    </ul>
    <ul :if={@status.failed != []} id="backfill-failed" class="mt-3 flex flex-col gap-2">
      <li
        :for={f <- @status.failed}
        id={"failed-" <> f.chunk_id}
        class="rounded-lg bg-stuck-wash px-3 py-2.5"
      >
        <.failure
          id={"failed-" <> f.chunk_id <> "-failure"}
          there={@there}
          failure={job_failure(f, @project, @status, @failed_at, @sources, @from)}
        >
          <:title>{failed_name(f, @sources, @from)}</:title>
          {failed_line(f, @failed_at[f.chunk_id], @unlisted, @no_board)}
          <:retry>
            <%= if unlisted?(f, @unlisted) do %>
              <.add_board_button id={"add-board-" <> f.chunk_id} chunk={f.chunk_id} />
            <% else %>
              <.button
                id={"retry-" <> f.chunk_id}
                size="sm"
                phx-click="hs-retry"
                phx-value-chunk={f.chunk_id}
              >
                <.icon name="hero-arrow-path-mini" class="size-4" /> Retry
              </.button>
            <% end %>
          </:retry>
        </.failure>
      </li>
    </ul>
    """
  end

  defp count_line(%{source: :archive} = s),
    do:
      "#{s.done} of #{s.chunks} parts read, #{ProjectComponents.number(s.candidates)} #{plural(s.candidates, "possible fact")}" <>
        failed_note(s)

  defp count_line(s),
    do:
      "#{s.done} of #{s.chunks} read, #{ProjectComponents.number(s.candidates)} #{plural(s.candidates, "possible fact")}" <>
        failed_note(s)

  # What a failed job's Diagnose sends.
  defp job_failure(f, project, status, failed_at, sources, from) do
    %{
      what: "A backfill job on #{project.name}'s handover: #{failed_name(f, sources, from)}",
      error: f.reason || "no reason given",
      at: failed_at[f.chunk_id],
      records: [
        {"project", project.slug},
        {"backfill run", status.run.id},
        {"chunk", f.chunk_id},
        {"source", "#{f.source}#{if f.target, do: " " <> f.target}"}
      ],
      modules: ["Ontic.Backfill", job_module(f.source)]
    }
  end

  defp job_module(:archive), do: "Ontic.Jobs.Backfill.ArchiveChunk"
  defp job_module(:bw), do: "Ontic.Jobs.Backfill.BwBoard"
  defp job_module(:slack), do: "Ontic.Jobs.Backfill.SlackChannel"
  defp job_module(:jira), do: "Ontic.Jobs.Backfill.JiraFilter"
  defp job_module(:artifacts), do: "Ontic.Jobs.Backfill.Artifacts"
  defp job_module(_source), do: "Ontic.Jobs.Backfill"

  defp unlisted?(%{source: :bw, target: target}, unlisted), do: Map.has_key?(unlisted, target)
  defp unlisted?(_failed, _unlisted), do: false

  # The row names the board, so an unlisted one's reason reads short. A
  # path that is no bw board reads the same words whatever bw printed.
  defp failed_line(%{source: :bw, target: target} = f, at, unlisted, no_board) do
    cond do
      MapSet.member?(no_board, target) -> "#{failed(at)}. No bw board at #{target}."
      unlisted?(f, unlisted) -> "#{failed(at)}: this board is not on the board list."
      true -> failed_line(f, at)
    end
  end

  defp failed_line(f, at, _unlisted, _no_board), do: failed_line(f, at)

  defp failed_line(f, at),
    do: "#{failed(at)}: #{String.trim_trailing(f.reason || "no reason given", ".")}."

  defp failed_note(%{failed: 0}), do: ""
  defp failed_note(%{failed: n}), do: ", #{n} failed"

  defp percent(_done, 0), do: 0
  defp percent(done, total), do: round(done * 100 / total)

  @doc """
  How a chunk source reads on the Backfill row: the archive as
  "<from>'s conversation", or by its own name given as `{:named, name}`.
  """
  @spec source_name(atom(), String.t() | {:named, String.t()}) :: String.t()
  def source_name(:archive, {:named, name}), do: name
  def source_name(:archive, from), do: "#{from}'s conversation"
  def source_name(:slack, _from), do: "Slack"
  def source_name(:jira, _from), do: "Jira"
  def source_name(:bw, _from), do: "bw"
  def source_name(:artifacts, _from), do: "Files"

  defp failed_name(%{source: :archive, n: n}, _sources, from),
    do: "#{source_name(:archive, from)}, part #{n + 1}"

  defp failed_name(%{target: target} = f, sources, from) when is_binary(target) do
    case Enum.find(sources, &((&1["id"] || &1["name"]) == target)) do
      %{"kind" => kind, "name" => name} -> "#{kind_label(kind)} #{name}"
      nil -> "#{source_name(f.source, from)} #{target}"
    end
  end

  defp failed_name(%{source: source}, _sources, from), do: source_name(source, from)

  # "Failed at 09:12", or "Failed" when the time is unknown.
  defp failed(nil), do: "Failed"
  defp failed(at), do: "Failed #{Stamp.at(at)}"

  ## Digest

  @doc """
  The digest's counts by review state and by source, each a link to the
  project's filter for it, the merges it proposes and what it left out. Without a
  `base`, for a project on a linked machine, the counts link nowhere.
  """
  attr :base, :string, default: nil
  attr :acts, :boolean, default: false, doc: "whether its merges have their buttons"
  attr :stats, :map, required: true
  attr :digest, :map, required: true

  def digest_body(assigns) do
    assigns =
      assign_new(assigns, :source_count, fn %{digest: digest} ->
        digest[:source_count] || length(digest.by_source)
      end)

    ~H"""
    <p class="text-body-sm text-ink-2">
      {ProjectComponents.number(@digest.facts)} {plural(@digest.facts, "fact")} from {@source_count} {plural(
        @source_count,
        "source"
      )}. A thumbs up clears this digest but confirms none of its facts. Confirm them one by one, or approve a report or draft that cites them.
    </p>
    <p class="mt-3 mb-1.5 text-caption font-semibold tracking-snug text-graphite">
      By state
    </p>
    <div id="digest-states" class="flex flex-wrap gap-1.5">
      <.chip
        :for={{state, label} <- states(@stats)}
        id={"digest-review-" <> state}
        href={@base && @base <> "?review=" <> state}
        label={label}
        n={@stats[state]}
      />
    </div>
    <p
      :if={@digest.by_source != []}
      class="mt-3 mb-1.5 text-caption font-semibold tracking-snug text-graphite"
    >
      By source
    </p>
    <div :if={@digest.by_source != []} id="digest-sources" class="flex flex-wrap gap-1.5">
      <.chip
        :for={s <- Enum.take(@digest.by_source, 8)}
        id={"digest-source-" <> s.id}
        href={@base && @base <> "?source=" <> s.id}
        label={s.label}
        n={s.count}
      />
      <span :if={@source_count > 8} class="self-center px-1 text-meta text-graphite">
        and {@source_count - 8} more{if @base, do: " under Sources on Overview"}
      </span>
    </div>
    <div :if={@digest.merges != []} id="digest-merges" class="mt-3">
      <p class="mb-1.5 text-caption font-semibold tracking-snug text-graphite">
        Merges it proposes
      </p>
      <ul class="flex flex-col divide-y divide-line rounded-lg border border-line">
        <li
          :for={m <- @digest.merges}
          id={"digest-merge-#{m[:a_id]}-#{m[:b_id]}"}
          class="flex flex-col gap-2 px-3 py-2.5 text-body-sm desk:flex-row desk:items-center desk:justify-between desk:gap-4"
        >
          <span class="flex min-w-0 flex-col gap-0.5">
            <span class="flex flex-wrap items-baseline gap-x-2">
              <b class="font-semibold text-ink">{m.a}</b>
              <span class="text-graphite">and</span>
              <b class="font-semibold text-ink">{m.b}</b>
            </span>
            <span class="text-meta text-graphite tabular-nums">{m.why}</span>
          </span>
          <span
            :if={@acts && m[:a_id]}
            class="flex shrink-0 items-center gap-2 self-end desk:self-auto"
          >
            <.button
              :if={m.kind == "node"}
              id={"digest-not-same-#{m.a_id}-#{m.b_id}"}
              intent={:tertiary}
              size="sm"
              phx-click="hs-not-same"
              phx-value-a={m.a_id}
              phx-value-b={m.b_id}
            >
              Keep separate
            </.button>
            <.button
              id={"digest-merge-#{m.kind}-#{m.a_id}-#{m.b_id}"}
              size="sm"
              phx-click="hs-merge"
              phx-value-kind={m.kind}
              phx-value-a={m.a_id}
              phx-value-b={m.b_id}
              aria-label={"Merge #{m.b} into #{m.a}"}
            >
              Merge
            </.button>
          </span>
        </li>
      </ul>
    </div>
    <p
      :if={@digest[:merges_note]}
      id="digest-merges-note"
      class="mt-3 text-meta text-graphite"
    >
      {@digest.merges_note}
    </p>
    <p class="mt-3 flex items-start gap-1.5 text-meta text-graphite">
      <.icon name="hero-shield-check-micro" class="mt-0.5 size-3.5 shrink-0" />
      <span>
        Ontic left out {@digest.secrets} {plural(@digest.secrets, "secret")} and read {@digest.coverage.done} of {@digest.coverage.total} parts of the archive.
      </span>
    </p>
    """
  end

  # The review states with a count to show: unreviewed always, the others
  # when they hold any fact.
  defp states(stats) do
    for {state, label} <- [
          {"unreviewed", "Unreviewed"},
          {"conflict", "Conflicts"},
          {"changed", "Changed by an agent"},
          {"gone", "Source gone"}
        ],
        state == "unreviewed" or Map.get(stats, state, 0) > 0,
        do: {state, label}
  end

  attr :id, :string, required: true
  attr :href, :string, default: nil
  attr :label, :string, required: true
  attr :n, :integer, required: true

  defp chip(%{href: nil} = assigns) do
    ~H"""
    <span
      id={@id}
      class="inline-flex min-h-(--o-control-sm) items-center gap-1.5 rounded-md bg-well px-2.5 text-meta font-semibold text-ink-2"
    >
      <span class="max-w-60 truncate">{@label}</span>
      <.badge tone={:quiet}>{ProjectComponents.number(@n)}</.badge>
    </span>
    """
  end

  defp chip(assigns) do
    ~H"""
    <.link
      id={@id}
      patch={@href}
      class="inline-flex min-h-(--o-control-sm) items-center gap-1.5 rounded-md border border-line bg-raised px-2.5 text-meta font-semibold text-ink-2 transition-colors duration-(--o-dur-fast) hover:border-line-strong hover:text-ink max-desk:min-h-(--o-hit)"
    >
      <span class="max-w-60 truncate">{@label}</span>
      <.badge tone={:quiet}>{ProjectComponents.number(@n)}</.badge>
    </.link>
    """
  end

  ## The digest toast

  @doc "The digest's thumbs-up toast, with Undo: it reopens the digest item."
  attr :toast, :map, default: nil

  def hs_toast(assigns) do
    ~H"""
    <.toast
      :if={@toast}
      id="hs-toast"
      icon={if(Map.get(@toast, :undo, "hs-undo") == "hs-undo", do: "hero-hand-thumb-up-mini")}
      undo={Map.get(@toast, :undo, "hs-undo")}
      undo_value={%{change: @toast.change_id}}
      dismiss="hs-dismiss-toast"
    >
      {@toast.text}
    </.toast>
    """
  end

  @doc "A word in the singular for 1 and the plural otherwise."
  @spec plural(integer(), String.t()) :: String.t()
  def plural(1, word), do: word
  def plural(_n, word), do: word <> "s"
end
