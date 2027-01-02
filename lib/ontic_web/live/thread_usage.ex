defmodule OnticWeb.ThreadUsage do
  @moduledoc """
  The first part of Logs, Usage: what the open thread used at API prices, with the helpers and
  workers it started (ontic.web.threads.req.thread_usage).

  It reads beside the render: as the tab opens, for another period, and after the sidebar said
  that something moved, at most every 15 seconds. A tap on a helper or a worker shows that one
  alone, from what was read already.
  """
  use OnticWeb, :live_component

  alias Ontic.Harness.Models
  alias Ontic.Fleet.Remote
  alias Ontic.{Instances, Stamp, Tokens}
  alias Ontic.Usage.{Report, Spend}
  alias OnticWeb.Components.Marks
  alias OnticWeb.ThreadLive.{Info, Usage}

  @rest to_timeout(second: 15)
  @few 20
  @periods [
    {"1h", "Last hour"},
    {"24h", "Last 24 hours"},
    {"7d", "Last 7 days"},
    {"month", "This month"},
    {"ytd", "This year"},
    {"all", "All time"}
  ]

  @impl Phoenix.LiveComponent
  def mount(socket), do: {:ok, blank(assign(socket, place: nil))}

  defp blank(socket) do
    assign(socket,
      report: :reading,
      period: nil,
      picked: nil,
      member: nil,
      all?: false,
      read_at: nil,
      later: nil
    )
  end

  @impl Phoenix.LiveComponent
  def update(%{again: later}, %{assigns: %{later: later}} = socket), do: {:ok, read(socket)}
  def update(%{again: _old}, socket), do: {:ok, socket}

  def update(assigns, %{assigns: before} = socket) do
    socket = assign(socket, assigns)
    now = socket.assigns

    cond do
      not connected?(socket) ->
        {:ok, socket}

      now.place != before.place or now.focus != before[:focus] ->
        {:ok, socket |> blank() |> read()}

      now.threads != before[:threads] ->
        {:ok, soon(socket)}

      true ->
        {:ok, socket}
    end
  end

  defp soon(%{assigns: %{later: nil, read_at: at}} = socket) do
    later = make_ref()
    left = max(@rest - (now() - (at || 0)), 0)
    send_update_after(socket.assigns.myself, [again: later], left)
    assign(socket, later: later)
  end

  defp soon(socket), do: socket

  defp read(%{assigns: %{place: place, focus: focus, picked: picked} = assigns} = socket) do
    %{thread: thread, session: session} = assigns
    asked = {place, focus, picked}

    socket
    |> assign(read_at: now(), later: nil)
    |> start_async(:report, fn ->
      began = if is_binary(place), do: Info.began(thread, session)
      {asked, Usage.read(place, picked, began, focus)}
    end)
  end

  defp now, do: System.monotonic_time(:millisecond)

  @impl Phoenix.LiveComponent
  def handle_async(:report, {:ok, {asked, report}}, %{assigns: assigns} = socket) do
    cond do
      asked != {assigns.place, assigns.focus, assigns.picked} ->
        {:noreply, socket}

      is_map(report) ->
        member = if Enum.any?(report.members, &(&1.id == assigns.member)), do: assigns.member
        {:noreply, assign(socket, report: report, period: report.period, member: member)}

      # A machine that went away leaves what stands there.
      report == :unknown and is_map(assigns.report) and assigns.period == assigns.picked ->
        {:noreply, socket}

      true ->
        {:noreply, assign(socket, report: report, period: assigns.picked || "all")}
    end
  end

  def handle_async(:report, {:exit, _reason}, %{assigns: %{report: :reading}} = socket),
    do: {:noreply, assign(socket, report: :unknown)}

  def handle_async(:report, {:exit, _reason}, socket), do: {:noreply, socket}

  @impl Phoenix.LiveComponent
  def handle_event("period", %{"period" => period}, socket) do
    if List.keymember?(@periods, period, 0),
      do: {:noreply, socket |> assign(picked: period, period: period) |> read()},
      else: {:noreply, socket}
  end

  def handle_event("member", %{"id" => id}, socket),
    do: {:noreply, assign(socket, member: id, all?: false)}

  def handle_event("back", _params, socket),
    do: {:noreply, assign(socket, member: nil, all?: false)}

  def handle_event("all", _params, socket), do: {:noreply, update(socket, :all?, &(!&1))}

  @impl Phoenix.LiveComponent
  def render(%{report: %{} = report, member: member} = assigns) do
    lines = Report.of(report, member)
    started = Report.started(report)
    sessions = Report.sessions(report, member)

    assigns =
      assign(assigns,
        periods: @periods,
        lines: lines,
        total: Report.total(lines),
        own: Report.total(Report.of(report, "own")),
        one: member && Enum.find(report.members, &(&1.id == member)),
        started: started,
        known: Enum.filter(started, & &1.known?),
        models: Report.by_model(lines),
        sessions: sessions,
        shown: if(assigns.all?, do: sessions, else: Enum.take(sessions, @few)),
        few: @few,
        host: host(assigns.place)
      )

    ~H"""
    <section id={@id} aria-labelledby={@id <> "-title"} class="grid min-w-0 grid-cols-1 gap-3 px-2">
      <.head id={@id} one={@one} period={@period} periods={@periods} target={@myself} />
      <dl
        id={@id <> "-receipt"}
        aria-busy={@period != @report.period && "true"}
        class="grid gap-1 text-meta tabular-nums"
      >
        <div class="flex justify-end text-caption text-graphite" aria-hidden="true">API price</div>
        <%= cond do %>
          <% @one -> %>
            <.sum label={"This " <> kind(@one)} total={@total} strong />
          <% @started == [] -> %>
            <.sum label="This thread" total={@total} strong />
          <% true -> %>
            <.sum label="This thread alone" total={@own} />
            <.sum
              label={"Helpers & workers (#{length(@known)})"}
              total={Report.total(@lines -- Report.of(@report, "own"))}
            />
            <div class="border-t border-line-strong pt-1">
              <.sum label="Together" total={@total} strong />
            </div>
        <% end %>
      </dl>
      <p id={@id <> "-note"} class="text-caption text-graphite">
        {notes(@report, @total, @one, @started)}
      </p>

      <div class="divide-y divide-line border-y border-line">
        <.fold_row id={@id <> "-models"} label="Models" detail={model_names(@models)}>
          <.line :for={m <- @models}>
            <Marks.harness_mark harness={m.harness} class="size-3 shrink-0" />
            <span class="grid min-w-0 flex-1">
              <span class="truncate text-ink">{model(m.model)}</span>
              <span :if={m.assumed} class="text-caption text-graphite">assumed price</span>
            </span>
            <span class="shrink-0 text-caption text-graphite">{Tokens.short(m.all)}</span>
            <.price total={m} />
          </.line>
        </.fold_row>

        <.fold_row
          hidden={@one != nil}
          id={@id <> "-started"}
          label="Helpers & workers"
          detail={started_words(@started, @host)}
        >
          <button
            :for={m <- @started}
            type="button"
            disabled={!m.known?}
            data-control
            data-member={m.id}
            phx-click={JS.push("member", value: %{id: m.id}, target: @myself)}
            class="flex min-h-(--o-hit) w-full min-w-0 items-center gap-2 rounded-md text-left text-meta enabled:cursor-pointer enabled:hover:bg-hover"
          >
            <span class="grid min-w-0 flex-1">
              <span class="flex min-w-0 items-center gap-1 text-ink">
                <span class="truncate">{m.name || "A " <> kind(m)}</span>
                <.icon
                  :if={m.known?}
                  name="hero-chevron-right-micro"
                  class="size-4 shrink-0 text-icon"
                />
              </span>
              <span class="flex min-w-0 items-center gap-1.5 text-caption text-graphite">
                <Marks.harness_mark :if={m.harness} harness={m.harness} class="size-3 shrink-0" />
                {String.capitalize(kind(m))}
                <Marks.instance_tag name={m.machine || @host} variant={:pill} />
              </span>
            </span>
            <.price :if={m.known?} total={m} />
            <span :if={!m.known?} class="shrink-0 text-graphite">Not known</span>
          </button>
        </.fold_row>

        <.fold_row
          hidden={@one != nil}
          id={@id <> "-sessions"}
          label="Sessions"
          detail={session_words(@sessions)}
        >
          <.link
            :for={s <- @shown}
            navigate={session_path(s, @place)}
            data-control
            class="flex min-h-(--o-hit) min-w-0 items-center gap-2 rounded-md text-meta hover:bg-hover"
          >
            <Marks.harness_mark harness={s.harness} class="size-3 shrink-0" />
            <span class="grid min-w-0 flex-1">
              <span class="truncate text-ink">{session_model(s)}</span>
              <span class="truncate text-caption text-graphite">
                {Stamp.range(s.started_at, s.ended_at)}
              </span>
            </span>
            <.price total={s} />
          </.link>
          <.button
            :if={length(@sessions) > @few}
            type="button"
            intent={:tertiary}
            size="sm"
            aria-expanded={to_string(@all?)}
            phx-click="all"
            phx-target={@myself}
            class="-ml-2"
          >
            {if @all?, do: "Show fewer", else: "Show all"}
          </.button>
        </.fold_row>

        <.fold_row id={@id <> "-tokens"} label="Tokens" detail={token_words(@total)}>
          <.line :for={{label, count} <- token_rows(@total.tokens)}>
            <span class={["min-w-0 flex-1", label == "of which thinking" && "pl-4 text-graphite"]}>
              {label}
            </span>
            <span class="shrink-0 text-ink">{Tokens.short(count)}</span>
          </.line>
        </.fold_row>
      </div>
    </section>
    """
  end

  def render(assigns) do
    assigns = assign(assigns, periods: @periods)

    ~H"""
    <section id={@id} aria-labelledby={@id <> "-title"} class="grid min-w-0 grid-cols-1 gap-3 px-2">
      <.head id={@id} period={@period} periods={@periods} target={@myself} />
      <p class="flex items-center gap-2 text-meta text-graphite" role="status">
        <%= case @report do %>
          <% :reading -> %>
            <.spinner size="sm" /> Loading
          <% :unknown -> %>
            Not known. Its machine gave no answer.
          <% nil -> %>
            Nothing ran in this thread yet.
        <% end %>
      </p>
    </section>
    """
  end

  attr :id, :string, required: true
  attr :one, :map, default: nil
  attr :period, :string, default: nil
  attr :periods, :list, required: true
  attr :target, :any, required: true

  defp head(assigns) do
    ~H"""
    <div class="flex min-h-(--o-control-sm) min-w-0 items-center justify-between gap-2">
      <h3 id={@id <> "-title"} class="flex min-w-0 text-meta font-semibold text-graphite">
        <span :if={!@one}>This thread</span>
        <.button
          :if={@one}
          id={@id <> "-back"}
          type="button"
          intent={:tertiary}
          size="sm"
          aria-label={"Back to the thread from " <> (@one.name || "this " <> kind(@one))}
          phx-click="back"
          phx-target={@target}
          class="-ml-2 min-w-0"
        >
          <.icon name="hero-chevron-left-mini" class="size-4 shrink-0" />
          <span class="truncate">{@one.name || String.capitalize(kind(@one))}</span>
        </.button>
      </h3>
      <.menu :if={@period} id={@id <> "-period"} label="Period" class="shrink-0">
        <:trigger
          label={"Period: " <> period_label(@period)}
          class="inline-flex min-h-(--o-control-sm) items-center gap-1 rounded-md px-2 text-meta font-semibold text-ink-2 enabled:hover:bg-hover max-desk:min-h-(--o-hit)"
          chevron="hero-chevron-down-micro"
        >
          {period_label(@period)}
        </:trigger>
        <:item
          :for={{value, label} <- @periods}
          id={@id <> "-period-" <> value}
          checked={value == @period}
          on_pick={JS.push("period", value: %{period: value}, target: @target)}
        >
          {label}
        </:item>
      </.menu>
    </div>
    """
  end

  attr :label, :string, required: true
  attr :total, :map, required: true
  attr :strong, :boolean, default: false

  defp sum(assigns) do
    ~H"""
    <div class={["flex min-w-0 justify-between gap-3", @strong && "font-semibold"]}>
      <dt class={["min-w-0 truncate", if(@strong, do: "text-ink", else: "text-ink-2")]}>{@label}</dt>
      <dd class="shrink-0 text-ink">{price_words(@total)}</dd>
    </div>
    """
  end

  attr :total, :map, required: true

  defp price(assigns) do
    ~H"""
    <span class="w-20 shrink-0 text-right text-ink tabular-nums">{price_words(@total)}</span>
    """
  end

  slot :inner_block, required: true

  defp line(assigns) do
    ~H"""
    <div class="flex min-h-8 min-w-0 items-center gap-2 py-1 text-meta text-ink-2 tabular-nums">
      {render_slot(@inner_block)}
    </div>
    """
  end

  attr :id, :string, required: true
  attr :label, :string, required: true
  attr :detail, :string, required: true
  attr :hidden, :boolean, default: false, doc: "out of sight, and as open as it was"
  slot :inner_block, required: true

  # It says what it holds also while it is open, so the page reads the same.
  defp fold_row(assigns) do
    ~H"""
    <details
      id={@id}
      hidden={@hidden}
      phx-mounted={JS.ignore_attributes("open")}
      class="min-w-0"
    >
      <summary class="flex min-h-(--o-hit) min-w-0 cursor-pointer list-none items-center gap-1.5 text-meta hover:bg-hover desk:min-h-(--o-row) [&::-webkit-details-marker]:hidden">
        <.icon
          name="hero-chevron-right-micro"
          class="-ml-1 size-4 shrink-0 text-icon transition-transform duration-(--o-dur-fast) [details[open]>summary>&]:rotate-90"
        />
        <span class="shrink-0 font-semibold text-ink-2">{@label}</span>
        <span data-detail class="ml-auto min-w-0 truncate text-graphite tabular-nums">{@detail}</span>
      </summary>
      <div class="grid min-w-0 pb-2 pl-4">{render_slot(@inner_block)}</div>
    </details>
    """
  end

  defp period_label(period), do: @periods |> List.keyfind!(period, 0) |> elem(1)

  defp price_words(%{usd: nil, unpriced: n}) when n > 0, do: "No price"
  defp price_words(%{usd: nil}), do: "$0.00"
  defp price_words(%{usd: usd}), do: Spend.dollars(usd)

  defp kind(%{kind: :worker}), do: "worker"
  defp kind(%{kind: :helper}), do: "helper"

  # Each of these stands once under the receipt, never on a line of it.
  defp notes(report, total, one, started) do
    [
      "API price is the public list price.",
      total.usd && total.unpriced > 0 &&
        "#{Tokens.short(total.unpriced)} tokens have no known price.",
      !one && missing(Enum.reject(started, & &1.known?)),
      report.exact_from &&
        "Numbers are exact from #{Stamp.date(Stamp.local_date(report.exact_from))} on."
    ]
    |> Enum.filter(& &1)
    |> Enum.join(" ")
  end

  defp missing([]), do: nil

  defp missing(unknown) do
    machines = unknown |> Enum.map(& &1.machine) |> Enum.uniq() |> Enum.sort()
    {workers, helpers} = Enum.split_with(unknown, &(&1.kind == :worker))

    who =
      for {[_ | _] = some, one} <- [{helpers, "helper"}, {workers, "worker"}],
          do: count(length(some), one)

    "Without #{Enum.join(who, " and ")} on #{Enum.join(machines, " and ")}, not known now."
  end

  defp model(nil), do: "Model not reported"
  defp model(name), do: Models.label(name)

  defp model_names([]), do: "None in this time"

  defp model_names(models) do
    {two, more} = models |> Enum.map(&model(&1.model)) |> Enum.split(2)
    Enum.join(two, ", ") <> if(more != [], do: ", #{length(more)} more", else: "")
  end

  defp started_words([], _host), do: "None in this time"

  defp started_words(started, host) do
    machines = started |> Enum.map(&(&1.machine || host)) |> Enum.uniq() |> length()
    "#{length(started)} on #{count(machines, "machine")}"
  end

  defp session_words([]), do: "None in this time"

  defp session_words(sessions) do
    harnesses = sessions |> Enum.map(& &1.harness) |> Enum.uniq() |> length()

    "#{length(sessions)} across #{if harnesses == 1, do: "1 harness", else: "#{harnesses} harnesses"}"
  end

  defp count(1, one), do: "1 " <> one
  defp count(n, one), do: "#{n} #{one}s"

  defp session_model(%{model: nil}), do: "Model not reported"
  defp session_model(s), do: Models.with_effort(s.model, s.effort)

  defp token_words(%{all: 0}), do: "None in this time"

  defp token_words(%{all: all, tokens: tokens}),
    do: "#{Tokens.short(all)} (#{round(tokens.cache_read * 100 / all)}% cache read)"

  # A program that does not say how long a write lasts has it under one name.
  defp token_rows(t) do
    rest = t.cache_write - t.cache_write_5m - t.cache_write_1h

    [{"Input", t.input}, {"Cache read", t.cache_read}] ++
      [{"Cache write 5 minutes", t.cache_write_5m}, {"Cache write 1 hour", t.cache_write_1h}] ++
      if(rest > 0, do: [{"Cache write", rest}], else: []) ++
      [{"Output", t.output}, {"of which thinking", t.thinking}]
  end

  defp host({machine, _slug}), do: machine
  defp host(_key), do: Instances.name()

  defp session_path(s, place) do
    machine = s.machine || with({machine, _slug} <- place, do: machine, else: (_key -> nil))

    if machine in [nil, Instances.name()],
      do: ~p"/sessions/#{s.id}",
      else: Remote.session_path(machine, s.id)
  end
end
