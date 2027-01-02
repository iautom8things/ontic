defmodule OnticWeb.Components.Compactions do
  @moduledoc """
  The compactions of a thread's session (ontic.web.threads.req.compactions): the chip in the
  workbench, the list in Logs under Context, and the summary that a row, the divider in the
  thread and `?compact=` open in place of that tab. Each draws the same for a thread here and for
  one on a linked machine, from what `Ontic.Sessions.Compactions` gives.
  """
  use OnticWeb, :html

  import OnticWeb.ShellComponents, only: [badge: 1]
  import OnticWeb.StudioComponents, only: [thousands: 1]

  alias Ontic.{Stamp, Tokens}
  alias OnticWeb.{Markdown, PageLinks}

  @title "context-compactions-title"

  attr :compactions, :map, required: true
  attr :now, :any, required: true

  @doc "How often the context was compacted, and when last. A tap goes to the list."
  def chip(assigns) do
    ~H"""
    <div class="mt-2 flex min-w-0 items-center justify-between gap-3">
      <.button
        id="workbench-compactions"
        type="button"
        size="xs"
        intent={:secondary}
        phx-click="open_compactions"
        class="min-w-0"
      >
        <.icon name="hero-arrows-pointing-in-micro" class="size-3.5 shrink-0 text-icon" />
        <span class="truncate">{words(@compactions.count)}</span>
      </.button>
      <span
        :if={@compactions.last_at}
        class="shrink-0 text-caption whitespace-nowrap text-graphite tabular-nums"
      >
        {Stamp.stamp(@compactions.last_at, @now)}
      </span>
    </div>
    """
  end

  defp words(1), do: "1 compaction"
  defp words(count), do: "#{thousands(count)} compactions"

  attr :compactions, :map, required: true
  attr :href, :any, required: true, doc: "a compaction's id to the path that opens its summary"
  attr :reveal, :any, default: nil, doc: "`{key, id}`: the row to go back to, or nil for the list"
  attr :now, :any, required: true

  @doc "The list, the newest first. Codex encrypts its summaries, so its rows open nothing."
  def list(assigns) do
    assigns =
      assign(assigns,
        title: @title,
        locked?: Enum.any?(assigns.compactions.rows, &(not &1.summary?)),
        target: target(assigns.reveal, assigns.compactions.rows)
      )

    ~H"""
    <section
      id="context-compactions"
      aria-labelledby={@title}
      class="grid min-w-0 grid-cols-1 gap-1 border-t border-line pt-4"
    >
      <.reveal :if={@reveal} id="compactions-reveal" target={@target} key={elem(@reveal, 0)} />
      <h3 id={@title} class="flex items-center gap-2 text-meta font-semibold text-graphite">
        Compactions
        <.badge :if={@compactions.count > 0} id="context-compactions-count" tone={:quiet}>
          {@compactions.count}
        </.badge>
      </h3>
      <ul :if={@compactions.rows != []} class="grid min-w-0 grid-cols-1 divide-y divide-line">
        <li :for={row <- @compactions.rows} class="min-w-0">
          <.link
            :if={row.summary?}
            id={dom_id(row.id)}
            patch={@href.(row.id)}
            class="-mx-2 flex min-h-(--o-hit) min-w-0 items-center gap-2 rounded-md px-2 py-1.5 hover:bg-hover"
          >
            <.row_words row={row} now={@now} />
            <.icon name="hero-chevron-right-micro" class="size-4 shrink-0 text-icon" />
          </.link>
          <div
            :if={!row.summary?}
            id={dom_id(row.id)}
            class="flex min-h-(--o-hit) min-w-0 items-center gap-2 py-1.5"
          >
            <.row_words row={row} now={@now} />
          </div>
        </li>
      </ul>
      <p :if={@locked?} id="context-compactions-encrypted" class="text-caption text-graphite">
        {encrypted()}
      </p>
      <p
        :if={@compactions.state == :reading}
        id="context-compactions-reading"
        role="status"
        class="flex items-center gap-2 text-meta text-graphite"
      >
        <.spinner size="sm" /> Reading earlier ones
      </p>
      <p
        :if={@compactions.state == :failed}
        id="context-compactions-failed"
        role="status"
        class="text-meta text-graphite"
      >
        Earlier ones could not be read.
      </p>
      <p
        :if={@compactions.state == :read and @compactions.rows == []}
        id="context-compactions-none"
        class="text-meta text-graphite"
      >
        None yet.
      </p>
    </section>
    """
  end

  defp target({_key, id}, rows),
    do: if(Enum.any?(rows, &(&1.id == id and &1.summary?)), do: dom_id(id), else: @title)

  defp target(nil, _rows), do: nil

  defp dom_id(id), do: "compaction-" <> id

  attr :row, :map, required: true
  attr :now, :any, required: true

  defp row_words(assigns) do
    ~H"""
    <span class="grid min-w-0 flex-1 grid-cols-1 gap-0.5">
      <span class="flex min-w-0 items-baseline justify-between gap-3">
        <span class="min-w-0 truncate text-body-sm text-ink">{cause(@row.trigger)}</span>
        <span :if={drop(@row)} class="shrink-0 text-meta text-ink-2 tabular-nums">{drop(@row)}</span>
      </span>
      <span class="flex min-w-0 flex-wrap items-center justify-between gap-x-3 text-caption text-graphite">
        <span class="tabular-nums">{Stamp.stamp(@row.at, @now)}</span>
        <span :if={!@row.summary?} class="inline-flex items-center gap-1">
          <.icon name="hero-lock-closed-micro" class="size-3 shrink-0 text-icon" />
          Summary encrypted by Codex
        </span>
      </span>
    </span>
    """
  end

  defp cause(:auto), do: "Compacted on its own"
  defp cause(:manual), do: "After /compact"
  defp cause(_unknown), do: "Compacted"

  defp drop(%{pre_tokens: nil, post_tokens: nil}), do: nil
  defp drop(%{pre_tokens: pre, post_tokens: nil}), do: "from " <> Tokens.short(pre)
  defp drop(%{pre_tokens: nil, post_tokens: post}), do: "to " <> Tokens.short(post)

  defp drop(%{pre_tokens: pre, post_tokens: post}),
    do: "#{Tokens.short(pre)} → #{Tokens.short(post)}"

  attr :compact, :map,
    required: true,
    doc: "%{id, state, trigger, pre_tokens, post_tokens, at, summary, error}"

  attr :window, :any, default: nil, doc: "the tokens that the context window holds, where known"
  attr :back, :string, required: true, doc: "the thread's path without `?compact=`"
  attr :now, :any, required: true

  @doc """
  The summary of one compaction, in the place of Context: what caused it, how full the context
  was before and after, and the summary with its headings as folds.
  """
  def summary(assigns) do
    assigns = assign(assigns, at: time(assigns.compact[:at]), sections: sections(assigns.compact))

    ~H"""
    <div
      id="compact-view"
      data-state={state(@compact.state)}
      class="grid min-h-0 min-w-0 flex-1 grid-cols-1 content-start gap-4 overflow-y-auto overscroll-contain px-4 pt-2 pb-safe-sheet"
    >
      <div class="-mx-2 flex min-w-0 items-center justify-between gap-2">
        <.button id="compact-back" patch={@back} size="sm" intent={:tertiary}>
          <.icon name="hero-chevron-left-micro" class="size-4" /> Back to Context
        </.button>
        <.button
          :if={@compact.state == :ok}
          id="compact-copy"
          type="button"
          size="sm"
          intent={:tertiary}
          data-copy={@compact.summary}
        >
          <.icon name="hero-document-duplicate-micro" class="size-4" />
          <span data-copy-label>Copy summary</span>
        </.button>
      </div>
      <header class="grid min-w-0 grid-cols-1 gap-3">
        <div class="flex min-w-0 flex-wrap items-baseline justify-between gap-x-3">
          <%!-- The row that opened it is gone. Focus in this card lets Escape close it, not its neighbor. --%>
          <h2
            id="compact-title"
            tabindex="-1"
            phx-mounted={JS.focus()}
            class="text-body font-semibold text-ink outline-none"
          >
            {cause(@compact[:trigger])}
          </h2>
          <span :if={@at} id="compact-at" class="text-caption text-graphite tabular-nums">
            {Stamp.stamp(@at, @now)}
          </span>
        </div>
        <dl class="grid min-w-0 grid-cols-1 gap-2">
          <.size id="compact-before" label="Before" tokens={@compact[:pre_tokens]} window={@window} />
          <.size id="compact-after" label="After" tokens={@compact[:post_tokens]} window={@window} />
        </dl>
      </header>
      <%= case @compact.state do %>
        <% :loading -> %>
          <p
            id="compact-loading"
            class="flex items-center gap-2 text-meta text-graphite"
            aria-busy="true"
          >
            <.spinner size="sm" /> Loading the summary
          </p>
        <% :ok -> %>
          <div id="compact-summary" class="grid min-w-0 grid-cols-1 border-t border-line">
            <%= for {section, index} <- Enum.with_index(@sections) do %>
              <div :if={section.title == nil} class="md-prose min-w-0 py-3 text-body-sm text-ink">
                {html(section.text)}
              </div>
              <details
                :if={section.title}
                id={"compact-section-#{index}"}
                open={section.open?}
                phx-mounted={JS.ignore_attributes("open")}
                class="group/section min-w-0 border-b border-line"
              >
                <summary class="flex min-h-(--o-hit) cursor-pointer list-none items-center gap-2 rounded-md text-body-sm font-semibold text-ink hover:bg-hover [&::-webkit-details-marker]:hidden">
                  <span class="min-w-0 flex-1 wrap-anywhere">{section.title}</span>
                  <.icon
                    name="hero-chevron-down-micro"
                    class="size-4 shrink-0 text-icon group-open/section:rotate-180"
                  />
                </summary>
                <div class="md-prose min-w-0 pb-3 text-body-sm text-ink">{html(section.text)}</div>
              </details>
            <% end %>
          </div>
        <% state -> %>
          <p id={"compact-" <> state(state)} role="status" class="text-meta text-graphite">
            {missing(@compact)}
          </p>
      <% end %>
    </div>
    """
  end

  defp state({:not_copied, _machine}), do: "not-copied"
  defp state(state), do: to_string(state)

  defp missing(%{state: :error, error: error}), do: error
  defp missing(%{state: :encrypted}), do: encrypted()

  defp missing(%{state: {:not_copied, machine}}),
    do: "The summary stayed on #{machine}. This copy has only its numbers."

  defp missing(_gone), do: "The summary is no longer saved for this session."

  defp encrypted, do: "Codex encrypts its summaries, so they cannot be read here."

  attr :id, :string, required: true
  attr :label, :string, required: true
  attr :tokens, :any, required: true
  attr :window, :any, required: true

  defp size(assigns) do
    assigns =
      assign(assigns,
        percent:
          if(assigns.tokens && assigns.window,
            do: min(assigns.tokens * 100 / assigns.window, 100)
          )
      )

    ~H"""
    <div id={@id} class="grid min-w-0 grid-cols-1 gap-1">
      <div class="flex min-w-0 items-baseline justify-between gap-3 text-meta">
        <dt class="text-graphite">{@label}</dt>
        <dd class={["tabular-nums", if(@tokens, do: "text-ink", else: "text-graphite")]}>
          {if @tokens, do: thousands(@tokens), else: "Not reported"}
        </dd>
      </div>
      <.meter
        :if={@percent}
        id={@id <> "-meter"}
        label={@label <> " the compaction"}
        size={:line}
        value={@percent}
      />
    </div>
    """
  end

  defp html(text), do: raw(Markdown.to_html(text, from: PageLinks.from()))

  # Folds at the summary's own top headings. What stands before the first has no title.
  defp sections(%{state: :ok, summary: text}) do
    {lines, _fence} =
      text
      |> String.split("\n")
      |> Enum.map_reduce(nil, fn line, fence ->
        mark = with [_, mark] <- Regex.run(~r/^ {0,3}(`{3,}|~{3,})/, line), do: mark

        cond do
          fence == nil and mark != nil -> {{:text, line}, mark}
          fence == nil -> {heading(line), nil}
          mark != nil and String.starts_with?(mark, fence) -> {{:text, line}, nil}
          true -> {{:text, line}, fence}
        end
      end)

    top = for({:heading, level, _title, _line} <- lines, do: level) |> Enum.min(fn -> nil end)

    lines
    |> Enum.chunk_while(
      {nil, []},
      fn
        {:heading, ^top, title, _line}, chunk -> {:cont, chunk, {title, []}}
        {:heading, _level, _title, line}, {title, text} -> {:cont, {title, [line | text]}}
        {:text, line}, {title, text} -> {:cont, {title, [line | text]}}
      end,
      &{:cont, &1, nil}
    )
    |> Enum.map(fn {title, text} -> {title, text |> Enum.reverse() |> Enum.join("\n")} end)
    |> Enum.reject(fn {title, text} -> title == nil and String.trim(text) == "" end)
    |> Enum.map_reduce(0, fn
      {nil, text}, seen -> {%{title: nil, text: text, open?: true}, seen}
      {title, text}, seen -> {%{title: title, text: text, open?: seen < 2}, seen + 1}
    end)
    |> elem(0)
  end

  defp sections(_unread), do: []

  defp heading(line) do
    case Regex.run(~r/^ {0,3}([#]{1,6})\s+(.+?)\s*[#]*\s*$/, line) do
      [_, marks, title] ->
        {:heading, String.length(marks), String.replace(title, ~r/[*`]/, ""), line}

      nil ->
        {:text, line}
    end
  end

  defp time(%DateTime{} = at), do: at

  defp time("" <> _ = at) do
    case DateTime.from_iso8601(at) do
      {:ok, at, _offset} -> at
      _error -> nil
    end
  end

  defp time(_none), do: nil
end
