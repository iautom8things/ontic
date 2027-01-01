defmodule OnticWeb.UsageLive.Spend do
  @moduledoc """
  Spend on /usage (ontic.web.shell.req.usage_spend): what all sessions used in a time at API
  prices, on every machine, by what it was for, each with its share.

  One read answers all of it (`Ontic.Usage.Breakdown`), beside the render, for a new period, a
  new focus and a new thread. A pick of a table or a login asks nothing. The address keeps all
  picks. A new period keeps the old numbers, dimmed, until its own are there.
  """
  use OnticWeb, :live_component

  import Ecto.Query, only: [from: 2]

  alias Ontic.Agents.Agent
  alias Ontic.Fleet.Copies.Retire
  alias Ontic.Fleet.Store
  alias Ontic.Harness.Models
  alias Ontic.{Diagnose, Instances, Logins, Repo, Tokens}
  alias Ontic.PrWatcher.Watch
  alias Ontic.Threads.Thread
  alias Ontic.Usage.{Breakdown, Specs, Spend}
  alias Ontic.Workers.Worker
  alias OnticWeb.Components.Marks
  alias OnticWeb.DomainFocus
  alias OnticWeb.UsageLive.{Days, Export, Report}

  @few 20
  @months 6
  @tables [
    {"projects", "Projects", :project},
    {"tickets", "Tickets", :ticket},
    {"prs", "Pull requests", :pull},
    {"specs", "Specs", :spec},
    {"models", "Models", :model},
    {"harnesses", "Harnesses", :harness},
    {"logins", "Subscriptions", :login},
    {"machines", "Machines", :machine}
  ]
  @longer [{"ytd", "This year"}, {"all", "All time"}]
  @clock [{"1h", "Last hour"}, {"24h", "Last 24 hours"}, {"7d", "Last 7 days"}]

  ## The address

  @doc "The picks that the address has: `period`, `by`, `login` and `thread`."
  @spec picks(map()) :: %{
          period: String.t(),
          by: String.t(),
          login: String.t() | nil,
          thread: String.t() | nil
        }
  def picks(params) do
    %{
      period: if(period?(params["period"]), do: params["period"], else: month(Date.utc_today())),
      by: if(List.keymember?(@tables, params["by"], 0), do: params["by"], else: "projects"),
      login: text(params["login"]),
      thread: text(params["thread"])
    }
  end

  defp text(value), do: if(is_binary(value) and value != "", do: value)

  defp period?(period),
    do: month?(period) or List.keymember?(@longer ++ @clock, period, 0)

  defp month?(<<_year::binary-size(4), "-", _month::binary-size(2)>> = month),
    do: match?({:ok, _}, Date.from_iso8601(month <> "-01"))

  defp month?(_period), do: false

  @doc "The address of Spend with `picks`."
  @spec path(map()) :: String.t()
  def path(picks) do
    first = picks(%{})

    picks =
      for key <- ~w(period by login thread)a,
          value = picks[key],
          value != first[key],
          do: {key, value}

    "/usage?" <> URI.encode_query([{:tab, "spend"} | picks])
  end

  @doc "When `period` starts and ends, each nil for no end. A month is one of UTC."
  @spec range(String.t()) :: {DateTime.t() | nil, DateTime.t() | nil}
  def range(<<_year::binary-size(4), "-", _month::binary-size(2)>> = month) do
    first = Date.from_iso8601!(month <> "-01")
    {midnight(first), first |> Date.end_of_month() |> Date.add(1) |> midnight()}
  end

  def range(period), do: {Ontic.Usage.Report.since(period), nil}

  defp midnight(day), do: DateTime.new!(day, ~T[00:00:00.000000])
  defp month(day), do: Calendar.strftime(day, "%Y-%m")

  @doc "What `period` is called."
  @spec period_name(String.t()) :: String.t()
  def period_name(period) do
    case List.keyfind(@longer ++ @clock, period, 0) do
      {_period, name} -> name
      nil -> (period <> "-01") |> Date.from_iso8601!() |> Calendar.strftime("%B %Y")
    end
  end

  # Each item of the menu, and the head that starts its group.
  defp periods(picked) do
    first = Date.beginning_of_month(Date.utc_today())
    recent = for n <- 0..(@months - 1), do: first |> Date.shift(month: -n) |> month()
    months = if picked =~ "-" and picked not in recent, do: recent ++ [picked], else: recent

    for {head, periods} <- [
          {nil, Enum.map(months, &{&1, period_name(&1)})},
          {"Longer", @longer},
          {"Right now", @clock}
        ],
        {{period, name}, n} <- Enum.with_index(periods),
        do: %{period: period, name: name, head: if(n == 0, do: head)}
  end

  ## Reading

  @impl Phoenix.LiveComponent
  def mount(socket),
    do:
      {:ok,
       assign(socket,
         data: nil,
         asked: nil,
         failed: nil,
         all?: false,
         tokens?: false,
         refused: nil
       )}

  @impl Phoenix.LiveComponent
  def update(assigns, %{assigns: before} = socket) do
    socket = assign(socket, assigns)
    %{picks: picks, focus: focus} = socket.assigns
    socket = if picks != before[:picks], do: assign(socket, all?: false), else: socket
    asked = {picks.period, picks.thread, DomainFocus.wall(focus)}

    cond do
      not connected?(socket) or asked == before.asked ->
        {:ok, socket}

      # These numbers belong to another domain or thread.
      before.asked && Tuple.delete_at(asked, 0) != Tuple.delete_at(before.asked, 0) ->
        {:ok, socket |> assign(data: nil) |> read(asked)}

      true ->
        {:ok, read(socket, asked)}
    end
  end

  defp read(socket, {period, thread, only} = asked) do
    socket
    |> assign(asked: asked, failed: nil)
    |> start_async(:read, fn ->
      {from, to} = range(period)
      data = Breakdown.read(from, to, only: only, thread: thread)

      {asked,
       data
       |> Map.merge(%{for: asked, thread: thread && name(thread), watches: watches(data)})
       |> put_in([:names, :retired], retired(data.names.machine))}
    end)
  end

  defp name("thread:" <> id), do: named_row(Thread, id, :title)
  defp name("chat:" <> id), do: named_row(Agent, id, :name)

  defp name("worker:" <> ref),
    do: Repo.one(from w in Worker, where: w.ticket_ref == ^ref, select: w.title) || ref

  defp name(_other), do: "This thread"

  defp named_row(schema, id, field) do
    with {:ok, id} <- Ecto.UUID.cast(id),
         "" <> _ = name <-
           Repo.one(from r in schema, where: r.id == ^id, select: field(r, ^field)),
         do: name,
         else: (_none -> "This thread")
  end

  # A retired machine keeps its entry, with the link off. One whose link was taken out has none.
  defp retired(machines) do
    for {id, name} <- machines, !Store.get(name) or Retire.at(name), into: MapSet.new(), do: id
  end

  # The watch that has the details of a pull request.
  defp watches(%{rows: rows}) do
    numbers = for %{pull: {_repo, number}} <- rows, uniq: true, do: number

    from(w in Watch, where: w.pr_number in ^numbers, select: {{w.repo_slug, w.pr_number}, w.id})
    |> Repo.all()
    |> Map.new()
  end

  @impl Phoenix.LiveComponent
  def handle_async(:read, {:ok, {asked, data}}, %{assigns: %{asked: asked}} = socket),
    do:
      {:noreply,
       socket |> assign(data: Map.put(data, :specs, :asked)) |> read_specs(asked, data.rows)}

  def handle_async(:read, {:ok, _late}, socket), do: {:noreply, socket}

  def handle_async(:read, {:exit, reason}, socket),
    do: {:noreply, assign(socket, failed: reason, data: nil)}

  def handle_async(:specs, {:ok, {asked, specs}}, %{assigns: %{data: %{for: asked}}} = socket),
    do: {:noreply, update(socket, :data, &%{&1 | specs: specs})}

  def handle_async(:specs, {:exit, _reason}, %{assigns: %{data: %{}}} = socket),
    do: {:noreply, update(socket, :data, &%{&1 | specs: :failed})}

  def handle_async(:specs, _late, socket), do: {:noreply, socket}

  # Git knows which pull request was for which spec, and the page does not wait for it.
  defp read_specs(socket, {period, _thread, _only} = asked, rows) do
    start_async(socket, :specs, fn ->
      {from, _to} = range(period)
      {asked, Specs.read(rows, from)}
    end)
  end

  @impl Phoenix.LiveComponent
  def handle_event("pick", params, %{assigns: %{picks: picks}} = socket) do
    asked =
      for key <- ~w(period by login thread)a,
          is_map_key(params, Atom.to_string(key)),
          into: %{},
          do: {key, text(params[Atom.to_string(key)])}

    {:noreply, socket |> assign(refused: nil) |> push_patch(to: path(Map.merge(picks, asked)))}
  end

  def handle_event("all", _params, socket), do: {:noreply, update(socket, :all?, &(!&1))}

  # Numbers of an older time or focus never go out under the name of the new one.
  def handle_event(
        "report",
        _params,
        %{assigns: %{data: %{for: asked} = data, asked: asked, picks: picks}} = socket
      ) do
    file = "spend-#{picks.period}.csv"

    ask = %{
      domain:
        if(Enum.any?(shown_rows(data, picks.login), & &1.personal?), do: :personal, else: :work),
      file: file,
      csv: Export.csv(tables(data, picks)),
      message: Report.message(what(data, socket.assigns), file)
    }

    case Report.open(ask) do
      {:ok, path} -> {:noreply, push_navigate(socket, to: path)}
      {:error, why} -> {:noreply, assign(socket, refused: why)}
    end
  end

  def handle_event("report", _params, socket), do: {:noreply, socket}
  def handle_event("again", _params, socket), do: {:noreply, read(socket, socket.assigns.asked)}

  defp shown_rows(data, nil), do: data.rows
  defp shown_rows(data, login), do: Enum.filter(data.rows, &(&1.login == login))

  # What a report is about, in words.
  defp what(data, %{picks: picks, focus: focus}) do
    only = DomainFocus.wall(focus)

    Enum.join([
      "what the agents used ",
      time(picks.period),
      if(only != :all, do: " for #{only}", else: ""),
      if(picks.login, do: ", with the subscription #{login(data.names.login[picks.login]).name}"),
      if(data.thread, do: ", in the thread “#{data.thread}” with its workers")
    ])
  end

  defp time("ytd"), do: "this year"
  defp time("all"), do: "since the start"

  defp time(period) when period in ["1h", "24h", "7d"],
    do: "in the " <> String.downcase(period_name(period))

  defp time(month), do: "in " <> period_name(month)

  ## Drawing

  @impl Phoenix.LiveComponent
  def render(assigns) do
    picks = assigns.picks
    data = assigns.data
    all = (data && data.rows) || []
    rows = if picks.login, do: Enum.filter(all, &(&1.login == picks.login)), else: all
    names = data && data.names
    {_by, title, field} = List.keyfind!(@tables, picks.by, 0)

    assigns =
      assign(assigns,
        periods: periods(picks.period),
        tables: shown(data, picks.by),
        few: @few,
        title: title,
        field: field,
        total: Breakdown.total(rows),
        # The logins stay whole, so that another one can be picked.
        table: data && table(if(field == :login, do: all, else: rows), field, data),
        logins: data && field == :project && !picks.login && table(all, :login, data),
        login: picks.login && data && login(names.login[picks.login]),
        old?: data != nil and data.for != assigns.asked,
        slots: Days.slots(picks.period, range(picks.period), rows)
      )

    sums = for row <- assigns.table || [], do: row.sum

    assigns =
      assign(assigns,
        colors: Days.colors(sums),
        labels: Map.new(assigns.table || [], &{&1.sum.key, &1.name}),
        parts: if(data, do: parts(rows, field, data), else: [])
      )

    ~H"""
    <section id={@id} aria-label="Spend" class="mt-4 grid grid-cols-1 gap-4">
      <div class="flex min-w-0 flex-wrap items-center gap-2">
        <.menu id="spend-period" label="Period">
          <:trigger
            label={"Period: " <> period_name(@picks.period)}
            class="inline-flex min-h-(--o-control) items-center gap-1 rounded-md border border-edge bg-raised px-3 text-body-sm font-semibold text-ink enabled:hover:bg-hover max-desk:min-h-(--o-hit)"
            chevron="hero-chevron-down-micro"
          >
            {period_name(@picks.period)}
          </:trigger>
          <:item
            :for={item <- @periods}
            id={"spend-period-" <> item.period}
            heading={item.head}
            checked={item.period == @picks.period}
            on_pick={JS.push("pick", value: %{period: item.period}, target: @myself)}
          >
            {item.name}
          </:item>
        </.menu>
        <.export
          :if={@data && @total.all > 0}
          title={period_name(@picks.period)}
          summary={if month?(@picks.period), do: "Monthly summary", else: "Summary"}
          file={"spend-" <> @picks.period}
          total={@total}
          tables={tables(@data, @picks)}
        />
        <.button
          :if={@data && @total.all > 0}
          id="spend-report"
          phx-hook=".Report"
          type="button"
          intent={:secondary}
          phx-click="report"
          phx-target={@myself}
          phx-disable-with="Opening"
        >
          Make a report
        </.button>
        <p
          :if={@data == nil or @old?}
          role="status"
          class="flex items-center gap-2 text-meta text-graphite"
        >
          <.spinner :if={!@failed} /> {if !@failed, do: "Adding up"}
        </p>
      </div>

      <script :type={Phoenix.LiveView.ColocatedHook} name=".Report">
        // What they typed in a new thread and did not send goes along to the next new one (bring
        // in the Composer hook). The message of a report starts alone, so that stays where it is.
        export default {
          mounted() {
            this.el.addEventListener("click", () => {
              try { sessionStorage.removeItem("ontic:last-composer") } catch (_e) {}
            })
          }
        }
      </script>
      <.refusal :if={@refused} id="spend-report-refused">{@refused}</.refusal>

      <div :if={@picks.thread || @picks.login} class="flex min-w-0 flex-wrap gap-2">
        <.chip
          :if={@picks.thread}
          id="spend-thread"
          label={"Thread: #{(@data && @data.thread) || "This thread"}, with workers"}
          off="thread"
          target={@myself}
        />
        <.chip
          :if={@picks.login}
          id="spend-login"
          label={"Subscription: " <> ((@login && @login.name) || "Not in this time")}
          off="login"
          target={@myself}
        />
      </div>

      <.failure :if={@failed} id="spend-failed" failure={problem(@failed)}>
        Could not add up what was used.
        <:retry>
          <.button id="spend-again" size="sm" phx-click="again" phx-target={@myself}>Retry</.button>
        </:retry>
      </.failure>

      <div
        :if={@data}
        class={["@container grid grid-cols-1 gap-4", @old? && "opacity-50"]}
        aria-busy={to_string(@old?)}
        inert={@old?}
      >
        <p :if={@total.all == 0} id="spend-empty" class="px-1 text-body-sm text-graphite">
          Nothing was used in this time.
        </p>
        <div
          :if={@total.all > 0}
          class="grid gap-px overflow-hidden rounded-xl border border-line bg-line"
        >
          <dl id="spend-totals" class="grid grid-cols-1 gap-px @lg:grid-cols-2">
            <.cell id="spend-price" label="API price" value={Spend.dollars(@total.usd)}>
              <p class="text-meta text-graphite">At list price</p>
            </.cell>
            <.cell id="spend-tokens" label="Tokens" value={Tokens.short(@total.all)}>
              <.disclosure_button
                id="spend-tokens-toggle"
                controls="spend-tokens-parts"
                display="grid"
                class="group -ml-2.5 justify-self-start"
              >
                {cached(@total)}
                <.icon
                  name="hero-chevron-right-micro"
                  class="size-4 text-icon transition-transform duration-(--o-dur-fast) group-aria-expanded:rotate-90"
                />
              </.disclosure_button>
            </.cell>
          </dl>
          <dl id="spend-tokens-parts" class="hidden grid-cols-2 gap-px @xl:grid-cols-5">
            <.cell label="Input" value={Tokens.short(@total.tokens.input)} small />
            <.cell label="Cache read" value={Tokens.short(@total.tokens.cache_read)} small />
            <.cell
              label="Cache write 5 min"
              value={Tokens.short(@total.tokens.cache_write - @total.tokens.cache_write_1h)}
              small
            />
            <.cell
              label="Cache write 1 hour"
              value={Tokens.short(@total.tokens.cache_write_1h)}
              small
            />
            <.cell
              label="Output"
              value={Tokens.short(@total.tokens.output)}
              small
              class="col-span-2 @xl:col-span-1"
            >
              <p :if={@total.tokens.thinking > 0} class="text-caption text-graphite">
                of which {Tokens.short(@total.tokens.thinking)} thinking
              </p>
            </.cell>
          </dl>
        </div>
        <p :if={@total.all > 0} id="spend-counts" class="px-1 text-meta text-graphite tabular-nums">
          {counted(@total.turns, "turn")} in {counted(@total.sessions, "session")}.
          <span :if={@total.unpriced > 0}>
            {Tokens.short(@total.unpriced)} tokens have no known price and are in no share.
          </span>
        </p>

        <div :if={@total.all > 0} class="grid min-w-0 grid-cols-1 gap-2">
          <div class="hidden min-w-0 @3xl:block">
            <.segmented
              id="spend-by"
              label="By"
              name="by"
              value={@picks.by}
              on_pick={JS.push("pick", target: @myself)}
              options={for {by, name, _field} <- @tables, do: %{value: by, label: name}}
            />
          </div>
          <.menu id="spend-by-menu" label="By" class="justify-self-start @3xl:hidden">
            <:trigger
              label={"By: " <> @title}
              class="inline-flex min-h-(--o-control) items-center gap-1 rounded-md px-1 text-body-sm font-semibold text-ink enabled:hover:bg-hover max-desk:min-h-(--o-hit)"
              chevron="hero-chevron-down-micro"
            >
              By {String.downcase(@title)}
            </:trigger>
            <:item
              :for={{by, name, _field} <- @tables}
              id={"spend-by-menu-" <> by}
              checked={by == @picks.by}
              on_pick={JS.push("pick", value: %{by: by}, target: @myself)}
            >
              {name}
            </:item>
          </.menu>
          <Days.chart
            :if={@slots && @colors != %{}}
            rows={@parts}
            field={@field}
            slots={@slots}
            colors={@colors}
            names={@labels}
          />
          <.sums
            :if={@table != []}
            id="spend-table"
            colors={@colors}
            title={@title}
            rows={if @all?, do: @table, else: Enum.take(@table, @few)}
            data={@data}
            picked={@picks.login}
            target={@myself}
          />
          <.button
            :if={length(@table) > @few}
            id="spend-all"
            type="button"
            intent={:tertiary}
            size="sm"
            aria-expanded={to_string(@all?)}
            phx-click="all"
            phx-target={@myself}
            class="justify-self-start"
          >
            {if @all?, do: "Show fewer", else: "Show all #{length(@table)}"}
          </.button>
        </div>

        <.specs_note :if={@field == :spec && @total.all > 0} specs={@data.specs} />

        <div :if={@logins && @total.all > 0} class="grid min-w-0 grid-cols-1 gap-2">
          <h2 class="px-1 text-body-sm font-semibold text-ink">Subscriptions</h2>
          <.sums
            id="spend-logins"
            title="Subscriptions"
            rows={@logins}
            data={@data}
            target={@myself}
          />
        </div>
      </div>
    </section>
    """
  end

  # Specs is there once a project of these rows keeps some.
  defp shown(data, picked) do
    case data do
      %{specs: %{repos: [_ | _]}} -> @tables
      _none -> Enum.reject(@tables, fn {by, _, _} -> by == "specs" and by != picked end)
    end
  end

  attr :specs, :any, required: true

  defp specs_note(assigns) do
    ~H"""
    <p id="spend-specs-note" class="flex items-center gap-2 px-1 text-meta text-graphite">
      <.spinner :if={@specs == :asked} />
      {case @specs do
        :asked ->
          "Reading the specs"

        :failed ->
          "Could not read the specs of the projects."

        %{repos: []} ->
          "No project in this time keeps specs on this machine."

        _read ->
          "Only projects that keep specs are in this list. A pull request counts once it is merged."
      end}
    </p>
    """
  end

  attr :id, :string, required: true
  attr :label, :string, required: true
  attr :off, :string, required: true
  attr :target, :any, required: true

  defp chip(assigns) do
    ~H"""
    <span
      id={@id}
      class="inline-flex max-w-full min-w-0 items-center gap-1 rounded-md bg-well pl-2.5 text-meta font-semibold text-ink-2"
    >
      <span class="truncate">{@label}</span>
      <.icon_button
        id={@id <> "-off"}
        icon="hero-x-mark-micro"
        label="Show all"
        size="xs"
        phx-click={JS.push("pick", value: %{@off => ""}, target: @target)}
      />
    </span>
    """
  end

  attr :id, :string, default: nil
  attr :label, :string, required: true
  attr :value, :string, required: true
  attr :small, :boolean, default: false
  attr :class, :any, default: nil
  slot :inner_block

  defp cell(assigns) do
    ~H"""
    <div
      id={@id}
      class={[
        "grid content-start gap-0.5 bg-raised px-4",
        if(@small, do: "py-2.5", else: "py-3"),
        @class
      ]}
    >
      <dt class="text-meta text-graphite">{@label}</dt>
      <dd class={[
        "font-semibold text-ink tabular-nums",
        if(@small, do: "text-body-sm", else: "text-title")
      ]}>
        {@value}
      </dd>
      {render_slot(@inner_block)}
    </div>
    """
  end

  attr :id, :string, required: true
  attr :title, :string, required: true
  attr :rows, :list, required: true
  attr :data, :map, required: true
  attr :picked, :string, default: nil
  attr :colors, :map, default: %{}, doc: "the color of a row in the chart over the table"
  attr :target, :any, required: true

  # Four columns under their names, or the name over its tokens beside the price over its share.
  defp sums(assigns) do
    most = assigns.rows |> Enum.map(& &1.sum.usd) |> Enum.max(fn -> 0 end)
    assigns = assign(assigns, most: max(most, 0.01))

    ~H"""
    <div id={@id} class="min-w-0 rounded-xl border border-line bg-raised">
      <div
        class="hidden items-baseline gap-4 border-b border-line px-4 py-2 text-meta text-graphite @xl:flex"
        aria-hidden="true"
      >
        <span class="min-w-0 flex-1">{@title}</span>
        <span class={column()}>Tokens</span>
        <span class={column()}>API price</span>
        <span class={column()}>Share</span>
      </div>
      <ul class="divide-y divide-line">
        <li :for={row <- @rows} data-key={row.id}>
          <.row_link row={row} data={@data} picked={@picked} target={@target}>
            <span class="grid min-w-0 flex-1 gap-0.5">
              <span class="flex min-w-0 items-center gap-2">
                <Marks.harness_mark :if={row.harness} harness={row.harness} class="size-4" />
                <.icon
                  :if={row.sum.key == :ontic}
                  name="hero-cog-6-tooth-mini"
                  class="size-4 shrink-0 text-icon"
                />
                <span class={[
                  "min-w-0 truncate text-body-sm font-semibold",
                  if(row.sum.key == nil and not row.here?, do: "text-ink-2", else: "text-ink")
                ]}>
                  {row.name}
                </span>
                <span :if={row.more} class="shrink-0 text-meta text-graphite">{row.more}</span>
              </span>
              <span class="text-meta text-graphite tabular-nums @xl:hidden">
                {Tokens.short(row.sum.all)} tokens
              </span>
              <span aria-hidden="true" class="mt-0.5 flex h-1.5 rounded-full bg-well">
                <i
                  class={["rounded-full", @colors[row.sum.key] || Days.other()]}
                  style={"width:#{Float.round(row.sum.usd * 100 / @most, 2)}%"}
                >
                </i>
              </span>
            </span>
            <%!-- As wide in each row, so that the bars can be compared. --%>
            <span class="grid w-20 shrink-0 justify-items-end gap-0.5 tabular-nums @xl:contents">
              <span class={["hidden text-body-sm text-ink-2 @xl:block", column()]}>
                <span class="sr-only">Tokens</span> {Tokens.short(row.sum.all)}
              </span>
              <span class={["text-body-sm font-semibold text-ink", column()]}>
                <span class="sr-only">API price</span> {price(row.sum)}
              </span>
              <span class={["text-meta text-graphite @xl:text-body-sm @xl:text-ink-2", column()]}>
                <span class="sr-only">Share</span> {Export.share(row.sum.share)}
              </span>
            </span>
          </.row_link>
        </li>
      </ul>
    </div>
    """
  end

  attr :row, :map, required: true
  attr :data, :map, required: true
  attr :picked, :string, default: nil
  attr :target, :any, required: true
  slot :inner_block, required: true

  # A subscription narrows the other tables, and a pull request opens its details or GitHub.
  defp row_link(assigns) do
    assigns =
      assign(assigns,
        class:
          "relative flex min-h-(--o-row) w-full min-w-0 items-center gap-4 px-4 py-2.5 text-left",
        press: press(assigns)
      )

    ~H"""
    <button
      :if={is_struct(@press, JS)}
      type="button"
      phx-click={@press}
      aria-pressed={@row.field == :login && to_string(@row.sum.key == @picked)}
      class={[@class, "cursor-pointer hover:bg-hover aria-pressed:bg-well"]}
    >
      {render_slot(@inner_block)}
    </button>
    <a
      :if={is_binary(@press)}
      href={@press}
      target="_blank"
      rel="noopener noreferrer"
      class={[@class, "hover:bg-hover"]}
    >
      {render_slot(@inner_block)}
    </a>
    <div :if={!@press} class={@class}>{render_slot(@inner_block)}</div>
    """
  end

  defp press(%{row: %{field: :login, sum: %{key: key}}, picked: picked, target: target}) do
    value = if key == picked, do: "", else: key
    JS.push("pick", value: %{login: value}, target: target)
  end

  defp press(%{row: %{field: :pull, sum: %{key: {repo, number} = pull}}, data: data}) do
    case data.watches do
      %{^pull => id} -> JS.push("open_pr_details", value: %{id: id})
      _none -> "https://github.com/#{repo}/pull/#{number}"
    end
  end

  defp press(_row), do: nil

  defp column, do: "@xl:w-24 @xl:shrink-0 @xl:text-right"

  attr :title, :string, required: true
  attr :summary, :string, required: true
  attr :file, :string, required: true
  attr :total, :map, required: true
  attr :tables, :list, required: true

  defp export(assigns) do
    shown =
      Enum.filter(assigns.tables, &(&1.title in ["Projects", "Pull requests", "Subscriptions"]))

    assigns =
      assign(assigns,
        text: Export.summary(assigns.title, assigns.total, shown),
        csv:
          "text/csv;charset=utf-8," <>
            URI.encode(Export.csv(assigns.tables), &URI.char_unreserved?/1)
      )

    ~H"""
    <div class="relative">
      <.button
        id="spend-export"
        type="button"
        intent={:secondary}
        aria-haspopup="dialog"
        aria-expanded="false"
        phx-click={open_sheet("spend-export-sheet")}
      >
        Export <.icon name="hero-chevron-down-micro" class="size-4" />
      </.button>
      <.sheet
        id="spend-export-sheet"
        preopen={false}
        desk={:popover}
        anchor="#spend-export"
        align={:start}
        width={:panel}
        role="dialog"
        aria-labelledby="spend-export-title"
      >
        <div class="grid min-w-0 gap-3">
          <h2 id="spend-export-title" class="text-body-sm font-semibold text-ink">{@summary}</h2>
          <pre
            id="spend-export-text"
            class="max-h-80 min-w-0 overflow-auto rounded-md border border-line bg-well p-3 font-mono text-caption text-ink-2"
            tabindex="0"
            phx-no-format
          >{@text}</pre>
          <div class="flex flex-wrap gap-2">
            <.button id="spend-copy" type="button" intent={:primary} size="sm" data-copy={@text}>
              <span data-copy-label>Copy {String.downcase(@summary)}</span>
            </.button>
            <.button
              id="spend-csv"
              size="sm"
              intent={:secondary}
              href={{:data, @csv}}
              download={@file <> ".csv"}
            >
              Download CSV
            </.button>
          </div>
        </div>
      </.sheet>
    </div>
    """
  end

  ## Names and words

  # A report is read without the marks and links of the page, so its names say all.
  defp tables(data, %{login: login, period: period}) do
    rows = shown_rows(data, login)

    whole =
      for {_by, title, field} <- @tables do
        rows = for row <- table(rows, field, data), do: %{name: full(row), sum: row.sum}
        %{title: title, rows: rows}
      end

    whole ++ by_day(rows, data, Days.slots(period, range(period), rows))
  end

  # The projects of each day, or month, as a chart in a report needs them.
  defp by_day(_rows, _data, nil), do: []

  defp by_day(rows, data, {unit, _slots}) do
    for {slot, rows} <-
          rows |> Enum.group_by(&Days.start_of(&1.day, unit)) |> Enum.sort_by(&elem(&1, 0), Date) do
      rows =
        for row <- table(rows, :project, data),
            do: %{name: row.name, sum: %{row.sum | share: nil}}

      %{title: "Projects by #{unit}", date: Date.to_iso8601(slot), rows: rows}
    end
  end

  defp full(%{field: :login, harness: harness, name: name}) when harness != nil,
    do: "#{Marks.harness_text(harness)}, #{name}"

  defp full(%{field: :pull, more: "" <> _, sum: %{key: {repo, number}}, name: name}),
    do: "#{name} (#{repo} ##{number})"

  defp full(%{field: :ticket, more: "" <> _ = ref, name: name}), do: "#{name} (#{ref})"

  defp full(%{field: :spec, sum: %{key: {_repo, id}}, name: name}) when name != id,
    do: "#{name} (#{id})"

  defp full(row), do: row.name

  # What has no name of its own stands last, and Ontic's own work after it.
  defp table(rows, field, data) do
    names = if field == :spec and is_map(data.specs), do: data.specs.names, else: data.names

    rows
    |> parts(field, data)
    |> Breakdown.by(field)
    |> Enum.map(fn sum ->
      base = %{
        id: inspect(sum.key),
        field: field,
        sum: sum,
        more: nil,
        harness: nil,
        here?: false
      }

      Map.merge(base, named(field, sum.key, names))
    end)
    |> Enum.sort_by(&{&1.sum.key == :ontic, &1.sum.key == nil and not &1.here?})
  end

  # A pull request can be for several specs.
  defp parts(_rows, :spec, %{specs: none}) when is_atom(none), do: []
  defp parts(rows, :spec, %{specs: specs}), do: Specs.split(rows, specs)
  defp parts(rows, _field, _data), do: rows

  defp named(:project, :ontic, _names), do: %{name: "Ontic itself", more: "background work"}
  defp named(:project, nil, _names), do: %{name: "No project"}
  defp named(:project, key, names), do: %{name: names.project[key] || key}
  defp named(:ticket, nil, _names), do: %{name: "No ticket"}

  defp named(:ticket, ref, names),
    do: %{name: names.ticket[ref] || ref, more: names.ticket[ref] && ref}

  defp named(:pull, nil, _names), do: %{name: "No pull request"}

  defp named(:pull, {repo, number} = pull, names) do
    ref = "#{repo} ##{number}"
    %{name: names.pull[pull] || ref, more: names.pull[pull] && "##{number}"}
  end

  defp named(:spec, nil, _names), do: %{name: "No spec"}
  defp named(:spec, spec, names), do: %{name: names[spec]}
  defp named(:model, nil, _names), do: %{name: "Model not known"}
  defp named(:model, model, _names), do: %{name: Models.label(model)}

  defp named(:harness, name, _names) do
    harness = harness(name)
    %{name: if(harness, do: Marks.harness_text(harness), else: name), harness: harness}
  end

  defp named(:login, key, names), do: login(names.login[key])

  defp named(:machine, nil, _names), do: %{name: Instances.name(), here?: true}

  defp named(:machine, id, names) do
    name = names.machine[id] || "A machine that is gone"
    %{name: name, more: if(id in names.retired, do: "Retired")}
  end

  defp login(nil), do: %{name: "Not in this time", harness: nil}

  defp login({program, profile}) do
    harness = harness(program)
    account = harness && profile && Logins.name({harness, profile})
    %{name: account || profile || program, harness: harness}
  end

  # A linked machine can have a program that this Ontic does not know.
  defp harness(name), do: Enum.find(Models.harnesses(), &(Atom.to_string(&1) == name))

  defp price(%{usd: usd, unpriced: unpriced}) when usd == 0 and unpriced > 0, do: "No price"
  defp price(%{usd: usd}), do: Spend.dollars(usd)

  defp cached(%{all: all, tokens: tokens}),
    do: "#{round(tokens.cache_read * 100 / max(all, 1))}% read from cache"

  defp counted(1, what), do: "1 #{what}"

  defp counted(n, what),
    do: "#{n |> Integer.to_string() |> String.replace(~r/\B(?=(\d{3})+$)/, ",")} #{what}s"

  defp problem(reason) do
    Diagnose.failure(
      what: "Adding up what was used",
      error: inspect(reason),
      at: DateTime.utc_now(),
      modules: ["Ontic.Usage.Breakdown", "OnticWeb.UsageLive.Spend"],
      page: "/usage"
    )
  end
end
