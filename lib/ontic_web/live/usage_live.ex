defmodule OnticWeb.UsageLive do
  @moduledoc """
  /usage (ontic.web.shell.req.usage_page), in two tabs that the URL keeps.

  Limits (`?tab=limits`, the default) shows the quota windows of every account once, here and
  on the linked machines (`Ontic.Logins.everywhere/2`). Closest to a limit comes first with up
  to three windows ranked by `Ontic.Usage.Pace`, then each signed-in login's windows in columns
  that line up down the board, and the ones agent-usage could not read fold into one closing
  line. The head says once when the limits here were checked. Under them the quota pauses of the
  last 30 days fold into one row.

  Spend (`?tab=spend&period=2027-01&by=prs`) is `OnticWeb.UsageLive.Spend`: what the sessions of
  all machines used, by what it was for. Under it fold the tools of each machine in the same time.
  Both tabs lay out by their own width, not the window's, since a wide sidebar leaves a
  desktop page as narrow as a phone's.

  The pauses and the tools of a linked machine are asked of it (`OnticWeb.LinkedUsage`), each
  machine on its own, so a slow one holds up no other, and one that cannot answer says why.

  This machine's reads start on the connected mount, so the first paint runs no query and no
  command, and agent-usage never holds the page. Refresh limits measures again past the 60 second
  cache, and stays disabled with a spinner until the new limits land.
  """
  use OnticWeb, :live_view

  import OnticWeb.ShellComponents, only: [lamp: 1, page_head: 1, settings_page: 1]

  alias Ontic.{Activity, Diagnose, Logins, Stamp, Usage}
  alias Ontic.Fleet.{Protocol, Remote, Store}
  alias Ontic.Usage.{Pace, Summary}
  alias OnticWeb.{InstancesComponents, LinkedUsage, PrWatchView}
  alias OnticWeb.UsageLive.Spend
  alias Phoenix.LiveView.AsyncResult

  @impl Phoenix.LiveView
  def mount(params, _session, socket) do
    socket =
      assign(socket,
        tab: tab(params),
        picks: Spend.picks(params),
        ctx: nil,
        pr_detail: nil,
        selected: params["profile"],
        linked: %{},
        linked_for: nil,
        measured: %{},
        here: AsyncResult.loading(),
        here_for: nil
      )

    socket =
      if connected?(socket) do
        load_windows(socket, [])
      else
        assign(socket, windows: AsyncResult.loading())
      end

    {:ok, socket}
  end

  @impl Phoenix.LiveView
  def handle_params(params, _uri, socket) do
    socket = assign(socket, tab: tab(params), picks: Spend.picks(params), ctx: nil)
    {:noreply, socket |> ask_here() |> ask_linked()}
  end

  # Spend stands where Activity was, so its old address still leads there.
  defp tab(%{"tab" => tab}) when tab in ["spend", "activity"], do: :spend
  defp tab(_params), do: :limits

  @impl Phoenix.LiveView
  def handle_event("tab", %{"tab" => "spend"}, socket),
    do: {:noreply, push_patch(socket, to: Spend.path(socket.assigns.picks))}

  def handle_event("tab", _limits, socket), do: {:noreply, push_patch(socket, to: "/usage")}

  def handle_event("again", _params, socket),
    do: {:noreply, socket |> assign(here_for: nil) |> ask_here()}

  def handle_event("open_pr_details", %{"id" => id}, socket) do
    case PrWatchView.load_detail(id) do
      {:ok, %{group: group}} -> {:noreply, assign(socket, pr_detail: group)}
      _gone -> {:noreply, socket}
    end
  end

  def handle_event("close_pr_details", _params, socket),
    do: {:noreply, assign(socket, pr_detail: nil)}

  def handle_event("ask_machine", %{"machine" => name}, socket) do
    if is_map_key(socket.assigns.linked, name),
      do: {:noreply, ask(socket, name)},
      else: {:noreply, socket}
  end

  def handle_event("refresh", _params, socket),
    do: {:noreply, socket |> load_windows(force: true) |> measure_linked()}

  def handle_event("ctx_open", %{"row" => row} = params, socket) do
    {:noreply, assign(socket, :ctx, usage_context(row, params, socket.assigns))}
  end

  def handle_event("ctx_close", _params, socket), do: {:noreply, assign(socket, :ctx, nil)}

  ## Linked machines

  # Refresh limits asks every linked machine to measure its own logins too. `measured` holds
  # what came of it by name: `:asked`, `:done` or why there are no new numbers.
  defp measure_linked(socket) do
    peers = for %{enabled: true} = peer <- Store.list(), do: peer
    {able, old} = Enum.split_with(peers, &Protocol.takes_acts?/1)

    notes =
      for %{status: :online, name: name} <- old, into: %{} do
        older = "#{name} needs an update before its limits can be refreshed from here."
        {name, Ontic.Fleet.Reach.no_acts(name, older)}
      end

    for %{status: :online, name: name} <- able, reduce: assign(socket, :measured, notes) do
      socket ->
        socket
        |> update(:measured, &Map.put(&1, name, :asked))
        |> start_async({:measured, name}, fn -> Remote.measure_limits(name) end)
    end
  end

  # What the open tab shows of this machine beside its main part: the pauses of 30 days under
  # Limits, the tools of the period under Spend. Read once per tab, period and focus.
  defp ask_here(%{assigns: assigns} = socket) do
    asked = asked(assigns)

    if connected?(socket) and asked != assigns.here_for do
      socket
      |> assign(here_for: asked)
      |> assign_async(:here, fn -> {:ok, %{here: here(asked)}} end, reset: true)
    else
      socket
    end
  end

  defp asked(%{tab: :limits} = assigns), do: {:limits, nil, wall(assigns)}
  defp asked(%{tab: :spend, picks: picks} = assigns), do: {:spend, picks.period, wall(assigns)}
  defp wall(assigns), do: OnticWeb.DomainFocus.wall(assigns.domain_focus)

  defp here({:limits, nil, focus}), do: %{pauses: Summary.recent_pauses(focus)}

  defp here({:spend, period, focus}),
    do: %{tools: period |> Spend.range() |> Summary.tools_in(focus)}

  # Each linked machine's part, by name: its `summary`, whether it is being `asked`, and in
  # `note` why there is none. Asked once per tab, period and focus.
  defp ask_linked(%{assigns: assigns} = socket) do
    {_tab, _period, focus} = asked = asked(assigns)

    if connected?(socket) and assigns.linked_for != asked do
      linked =
        Map.new(LinkedUsage.machines(focus), fn {name, note} ->
          {name, %{summary: nil, asked: false, note: note, silent: note != nil}}
        end)

      for {name, %{note: nil}} <- linked,
          reduce: assign(socket, linked: linked, linked_for: asked) do
        socket -> ask(socket, name)
      end
    else
      socket
    end
  end

  defp ask(%{assigns: %{linked_for: {_tab, period, focus} = asked}} = socket, name) do
    socket
    |> put_linked(name, %{asked: true, note: nil})
    |> start_async({:linked, name}, fn ->
      # The sums of a range come along. Only the pauses need the long one.
      {asked, LinkedUsage.read(name, if(period, do: :day, else: :month), focus, period)}
    end)
  end

  defp put_linked(socket, name, fields),
    do:
      update(socket, :linked, &Map.replace_lazy(&1, name, fn part -> Map.merge(part, fields) end))

  @impl Phoenix.LiveView
  def handle_async({:measured, name}, answer, socket) do
    outcome =
      case answer do
        {:ok, :ok} -> :done
        {:ok, {:error, :offline}} -> "#{name} is out of reach. Its limits are the last it sent."
        {:ok, {:error, {:refused, words}}} -> "#{name}: #{words}"
        _late -> "#{name} did not answer in time. Its limits are the last it sent."
      end

    {:noreply, update(socket, :measured, &Map.put(&1, name, outcome))}
  end

  def handle_async(
        {:linked, name},
        {:ok, {asked, answer}},
        %{assigns: %{linked_for: asked}} = socket
      ) do
    part =
      case answer do
        {:ok, summary} -> %{summary: summary, asked: false, note: nil}
        {:error, why} -> %{summary: nil, asked: false, note: why}
      end

    {:noreply, put_linked(socket, name, part)}
  end

  def handle_async({:linked, _name}, {:ok, _for_another_time}, socket), do: {:noreply, socket}

  def handle_async({:linked, name}, {:exit, _reason}, socket) do
    why = "What the agents on #{name} did could not be read."
    {:noreply, put_linked(socket, name, %{summary: nil, asked: false, note: why})}
  end

  defp usage_context("usage-pause-" <> id, params, assigns) do
    with %{agent: agent} = pause <- Enum.find(all_pauses(assigns), &(&1.id == id)) do
      path = pause[:path] || "/sessions/" <> id

      row_context(params, agent || "Quota pause", [
        %{label: "Open session", icon: "hero-arrow-right-mini", navigate: path},
        %{
          label: "Copy session link",
          icon: "hero-link-mini",
          copy: path,
          copy_here: true
        }
      ])
    end
  end

  defp usage_context("usage-" <> _ = id, params, %{windows: %{result: harnesses}}) do
    profiles = Enum.flat_map(harnesses || [], & &1.profiles)

    profile =
      Enum.find(profiles, fn profile ->
        dom = dom_id(profile)

        id in [dom, dom <> "-signed-out"] or
          Enum.any?(Usage.limits(profile), &(closest_row_id(profile, &1) == id))
      end)

    if profile, do: profile_context(params, profile)
  end

  defp usage_context(_row, _params, _assigns), do: nil

  defp profile_context(params, row) do
    name = row.profile || (row.harness && harness_text(row.harness)) || "Usage"

    row_context(
      params,
      name,
      [
        %{
          label: "Open profiles",
          icon: "hero-arrow-right-mini",
          navigate: "/instances?tab=profiles"
        },
        row.profile &&
          %{label: "Copy profile name", icon: "hero-document-duplicate-mini", copy: row.profile}
      ]
      |> Enum.reject(&is_nil/1)
    )
  end

  # Those of every machine, the last one first.
  defp all_pauses(%{here: here, linked: linked}) do
    own = if here.ok? and here.result[:pauses], do: here.result.pauses, else: []

    there =
      for {name, %{summary: %{pauses: pauses}}} <- linked,
          pause <- pauses,
          do: Map.put(pause, :machine, name)

    Enum.sort_by(own ++ there, & &1.ended_at, {:desc, DateTime})
  end

  @impl Phoenix.LiveView
  def handle_info({:domain_focus_changed, _focus}, socket),
    do: {:noreply, socket |> assign(:ctx, nil) |> ask_here() |> ask_linked()}

  def handle_info({:ledger_changed, %{tables: tables}}, socket) do
    {:noreply, if("profile_domains" in tables, do: load_windows(socket, []), else: socket)}
  end

  def handle_info(_message, socket), do: {:noreply, socket}

  defp load_windows(socket, opts),
    do: OnticWeb.Live.Shell.assign_windows(socket, :windows, fn -> Logins.windows(opts) end)

  @impl Phoenix.LiveView
  def render(assigns) do
    ~H"""
    <Layouts.app
      chords={@chords}
      flash={@flash}
      look={@look}
      nav_active={@nav_active}
      current_path={@current_path}
      waiting={@waiting}
    >
      <.settings_page id="usage-page" active={@nav_active}>
        <.page_head crumbs={@crumbs} show_current_crumb={false}>
          <:description :if={@tab == :limits && checked_at(@windows)}>
            <span id="usage-checked">Checked {Stamp.at(checked_at(@windows))}</span>
          </:description>
          <:actions :if={@tab == :limits}>
            <.button
              id="usage-refresh"
              intent={:secondary}
              phx-click="refresh"
              disabled={checking?(@windows)}
              aria-busy={to_string(checking?(@windows))}
            >
              <%= if checking?(@windows) do %>
                <.spinner size="md" /> Checking limits
              <% else %>
                <.icon name="hero-arrow-path" class="size-4" /> Refresh limits
              <% end %>
            </.button>
          </:actions>
        </.page_head>

        <.row_menus
          id="usage-menus"
          rows="#usage-limits > li[data-profile-row], #usage-closest li, #usage-pauses a, #usage-signed-out a"
        >
          <div class="mt-4 flex flex-wrap items-center justify-between gap-x-3 gap-y-2">
            <.segmented
              id="usage-tabs"
              label="Usage"
              name="tab"
              value={@tab}
              on_pick="tab"
              options={[
                %{value: :limits, label: "Limits"},
                %{value: :spend, label: "Spend"}
              ]}
            />
          </div>
          <.limits
            :if={@tab == :limits}
            windows={@windows}
            selected={@selected}
            measured={@measured}
          />
          <.pauses
            :if={@tab == :limits}
            pauses={all_pauses(assigns)}
            notes={notes(@linked)}
            failed={@here.failed}
          />
          <.live_component
            :if={@tab == :spend}
            module={Spend}
            id="usage-spend"
            picks={@picks}
            focus={@domain_focus}
          />
          <.stops :if={@tab == :spend} here={@here} linked={@linked} />
        </.row_menus>
        <.row_context id="usage-ctx" ctx={@ctx} />
        <OnticWeb.Components.PrComponents.pr_details_drawer
          :if={@pr_detail}
          group={@pr_detail}
          now={DateTime.utc_now()}
          close="close_pr_details"
          on_check_now={nil}
          on_edit_wake={nil}
          on_stop={nil}
          page="/usage"
        />
      </.settings_page>
    </Layouts.app>
    """
  end

  # The login of ?profile=, so its row stays where one account has several.
  defp picked(harnesses, selected) do
    profile =
      harnesses
      |> Enum.flat_map(& &1.profiles)
      |> Enum.find(&(OnticWeb.Inspector.key(&1) == selected))

    profile && {profile.harness, profile.profile}
  end

  defp unknown_limits?(harnesses) do
    Enum.all?(harnesses, fn entry ->
      if no_reader?(entry),
        do: Enum.all?(entry.profiles, &(&1.windows == [])),
        else: entry.error == nil and entry.profiles == []
    end)
  end

  # Without agent-usage this machine reads no limits, but a linked one can still send its own.
  defp no_reader?(entry), do: entry.error == "agent-usage is not on PATH"

  attr :windows, AsyncResult, required: true

  attr :selected, :string, default: nil
  attr :measured, :map, required: true, doc: "what the linked machines answered to Refresh limits"

  defp limits(assigns) do
    ~H"""
    <.async_result :let={measured} assign={@windows}>
      <:loading>
        <p
          id="usage-windows-loading"
          class="flex items-center gap-2 px-1 text-body-sm text-graphite"
        >
          <.spinner /> Checking limits
        </p>
      </:loading>
      <:failed :let={reason}>
        <.failure id="usage-windows-failed" failure={problem("Reading the limits", reason)}>
          Could not read the limits.
          <:retry><.refresh_limits id="usage-windows-retry" /></:retry>
        </.failure>
      </:failed>
      <%!-- A refresh that fails keeps the last good limits, and the head still
           says when those were checked. --%>
      <.failure
        :if={@windows.failed}
        id="usage-refresh-failed"
        failure={problem("Refreshing the limits", @windows.failed)}
      >
        Could not refresh the limits.
        <:retry><.refresh_limits id="usage-refresh-retry" /></:retry>
      </.failure>
      <% harnesses = Logins.everywhere(measured, picked(measured, @selected)) %>
      <p
        :if={unknown_limits?(measured)}
        id="usage-unknown"
        class="mt-6 text-meta text-graphite"
      >
        {if unknown_limits?(harnesses), do: "Limits unknown", else: "Limits unknown on this machine"}. Spend comes from Ontic. Limits require reports from agent-usage.
      </p>
      <.closest harnesses={harnesses} />
      <section
        :if={not unknown_limits?(harnesses) or not unknown_limits?(measured)}
        id="usage-windows"
        aria-labelledby="usage-windows-title"
        class="@container mt-8 grid gap-2"
      >
        <h2 id="usage-windows-title" class="px-1 text-lead font-semibold text-ink">Limits</h2>
        <ul id="usage-limits" class="divide-y divide-line rounded-xl border border-line bg-raised">
          <%= for entry <- harnesses do %>
            <li
              :if={entry.error && not no_reader?(entry)}
              id={"usage-" <> Atom.to_string(entry.harness)}
              class="px-4 py-3"
            >
              <.failure
                id={"usage-" <> Atom.to_string(entry.harness) <> "-failed"}
                failure={problem("Reading the #{harness_text(entry.harness)} limits", entry.error)}
              >
                <:title><.harness_name harness={entry.harness} /></:title>
                Could not read these limits.
              </.failure>
            </li>
            <.profile_limits
              :for={profile <- signed_in(entry.profiles)}
              profile={profile}
              selected={@selected}
            />
          <% end %>
        </ul>
        <.signed_out_line profiles={Enum.flat_map(harnesses, &signed_out(&1.profiles))} />
      </section>
      <p
        :for={{name, note} <- limit_notes(@measured)}
        id={"usage-limits-note-" <> machine_key(name)}
        class="mt-2 px-1 text-body-sm text-graphite"
      >
        {note}
      </p>
    </.async_result>
    """
  end

  # What a machine answered to the last refresh says more than what its snapshot leaves out.
  defp limit_notes(measured) do
    said = for {name, note} when is_binary(note) <- measured, do: {name, note}
    asks = for {name, :asked} <- measured, do: {name, "Checking the limits on #{name}."}

    (said ++ asks)
    |> Enum.concat(LinkedUsage.limit_notes())
    |> Enum.uniq_by(&elem(&1, 0))
    |> Enum.sort()
  end

  attr :id, :string, required: true

  defp refresh_limits(assigns) do
    ~H"""
    <.button id={@id} size="sm" phx-click="refresh">Refresh limits</.button>
    """
  end

  attr :harnesses, :list, required: true

  # Up to three windows closest to a limit, from every profile, so the one
  # that needs a look comes first (Ontic.Usage.Pace).
  defp closest(assigns) do
    windows = measured(assigns.harnesses)
    assigns = assign(assigns, any?: windows != [], closest: Pace.closest(windows))

    ~H"""
    <section
      :if={@any?}
      id="usage-closest"
      aria-labelledby="usage-closest-title"
      class="mt-5 grid gap-2"
    >
      <h2 id="usage-closest-title" class="px-1 text-meta font-semibold text-graphite">
        Closest to a limit
      </h2>
      <p :if={@closest == []} id="usage-closest-calm" class="px-1 text-body-sm text-ink-2">
        Reported limits have room.
      </p>
      <ol
        :if={@closest != []}
        class="divide-y divide-line rounded-xl border border-line bg-raised"
      >
        <li
          :for={window <- @closest}
          id={closest_row_id(window, window)}
          tabindex="0"
          data-level={Pace.level(window)}
          class="grid gap-2 px-4 py-3"
        >
          <div class="flex flex-wrap items-baseline gap-x-2 gap-y-1">
            <span class="flex min-w-0 flex-wrap items-center gap-x-2 gap-y-1">
              <.harness_mark harness={window.harness} />
              <.profile_tag profile={window.profile} domain={window.domain} />
              <.instance_tag :if={window[:machine]} name={window.machine} variant={:pill} />
              <span class="text-body-sm font-semibold text-ink">{window_title(window)}</span>
            </span>
            <span class="ml-auto flex items-baseline gap-2">
              <.state_word window={window} />
              <span class="text-title font-semibold text-ink tabular-nums">
                {Pace.percent(window)}%<span class="ml-1 text-meta font-regular text-ink-2">used</span>
              </span>
            </span>
          </div>
          <.meter
            :if={is_number(window.used) and window.state != :error}
            id={closest_row_id(window, window) <> "-meter"}
            label={window_name(window.window) <> " used"}
            value={Pace.percent(window)}
            mark={window.state in [:ok, :blocked] && window.elapsed}
            tone={Pace.tone(window)}
            size={:md}
          />
          <p class="text-meta text-graphite">{window_line(window)}</p>
        </li>
      </ol>
    </section>
    """
  end

  attr :window, :map, required: true

  defp state_word(assigns) do
    ~H"""
    <span
      :if={Pace.status_words(@window)}
      data-state-word
      class={[
        "text-meta font-semibold",
        if(Pace.tone(@window) == :stuck, do: "text-stuck-ink", else: "text-ink")
      ]}
    >
      {Pace.status_words(@window)}
    </span>
    """
  end

  attr :profile, :map, required: true

  attr :selected, :string, default: nil

  defp profile_limits(assigns) do
    assigns =
      assign(assigns,
        id: dom_id(assigns.profile),
        limits: Usage.visible_limits(assigns.profile),
        credits: Usage.credits(assigns.profile),
        current:
          is_nil(assigns.profile[:machine]) and
            OnticWeb.Inspector.key(assigns.profile) == assigns.selected
      )

    # The state word sits once, on the window it belongs to, never again
    # on the profile's head line. The 5 hour windows and the longer ones each
    # keep a column of their own, so the pace ticks line up down the board.
    ~H"""
    <li
      id={@id}
      data-profile-row={is_nil(@profile[:machine])}
      tabindex="0"
      aria-current={@current && "true"}
      class={[
        current_bar(:row),
        "grid gap-x-4 gap-y-3 px-4 py-3 @xl:grid-cols-2 @3xl:grid-cols-11"
      ]}
    >
      <.reveal :if={@current} id="usage-reveal" target={@id} key={@id} />
      <div class="flex flex-wrap content-start items-center gap-x-2 gap-y-1 @xl:col-span-2 @3xl:col-span-3">
        <.harness_name harness={@profile.harness} />
        <.profile_tag profile={@profile.profile} domain={@profile.domain} />
        <.instance_tag :if={@profile[:machine]} name={@profile.machine} variant={:pill} />
        <.row_menu_button
          :if={!@profile[:machine]}
          id={@id <> "-more"}
          class="ml-auto desk:hidden"
        />
        <p
          :for={line <- about(@profile)}
          class="w-full text-caption wrap-anywhere text-graphite"
        >
          {line}
        </p>
      </div>
      <p
        :if={is_nil(@profile.error) and @limits == [] and @credits == []}
        class={[limits_width(), "text-meta text-graphite"]}
      >
        {Ontic.Agents.Presence.word(:idle)}
      </p>
      <div
        :for={window <- @limits}
        id={window_id(@id, window)}
        data-state={window.state}
        class={[
          "grid content-start gap-1.5 @3xl:col-span-4",
          if(window.window == "5h",
            do: "@xl:col-start-1 @3xl:col-start-4",
            else: "@xl:col-start-2 @3xl:col-start-8"
          )
        ]}
      >
        <div class="flex flex-wrap items-baseline gap-x-2 text-body-sm">
          <span class="font-semibold text-ink">
            {window_title(window)}
          </span>
          <span class="text-ink-2 tabular-nums">{used_words(window)}</span>
          <span class="ml-auto"><.state_word window={window} /></span>
        </div>
        <.meter
          :if={is_number(window.used) and window.state != :error}
          id={window_id(@id, window) <> "-meter"}
          label={window_name(window.window) <> " used"}
          value={Pace.percent(window)}
          mark={window.state in [:ok, :blocked] && window.elapsed}
          tone={Pace.tone(window)}
        />
        <p class="text-caption text-graphite">{window_line(window)}</p>
      </div>
      <p
        :for={credit <- @credits}
        class={[limits_width(), "border-t border-line pt-2 text-meta text-graphite tabular-nums"]}
      >
        {Usage.credit_words(credit)}
      </p>
    </li>
    """
  end

  # Whose account it is and where it is signed in. A linked machine's own login says when that
  # machine checked it, since the head speaks for this one.
  defp about(profile) do
    places =
      case profile[:signed_in] do
        [_, _ | _] = places ->
          "Signed in on " <> Enum.map_join(places, ", ", &"#{&1.machine} as #{&1.profile}")

        _one_place ->
          nil
      end

    checked =
      if profile[:machine] && profile.fetched_at, do: "Checked " <> Stamp.at(profile.fetched_at)

    own =
      if profile.profile == "default",
        do: "#{harness_text(profile.harness)}'s own login. No profile is picked."

    Enum.reject([profile[:account], own, places, checked], &is_nil/1)
  end

  # Under both columns of windows.
  defp limits_width, do: "@xl:col-span-2 @3xl:col-span-8 @3xl:col-start-4"

  attr :profiles, :list, required: true

  # Profiles agent-usage could not read fold into one line, each tag a
  # link to where they sign in.
  defp signed_out_line(assigns) do
    ~H"""
    <p
      :if={@profiles != []}
      id="usage-signed-out"
      class="flex flex-wrap items-center gap-x-3 gap-y-1 px-1 text-body-sm text-graphite"
    >
      <span>Limits unknown for</span>
      <.link
        :for={profile <- @profiles}
        id={dom_id(profile) <> "-signed-out"}
        navigate={
          if profile[:machine],
            do: InstancesComponents.tab_path("machines", profile.machine),
            else: InstancesComponents.tab_path("profiles")
        }
        class="o-chip relative inline-flex items-center gap-1 rounded-md hover:bg-hover"
      >
        <.harness_mark harness={profile.harness} />
        <.profile_tag profile={profile.profile} domain={profile.domain} />
        <.instance_tag :if={profile[:machine]} name={profile.machine} variant={:pill} />
      </.link>
    </p>
    """
  end

  attr :id, :string, default: nil
  attr :label, :string, required: true
  attr :value, :string, required: true
  attr :small, :boolean, default: false
  attr :class, :any, default: nil
  slot :inner_block

  defp total(assigns) do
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

  attr :here, AsyncResult, required: true
  attr :linked, :map, required: true

  # The tools of each machine in the time that Spend shows, each folded to one line.
  defp stops(assigns) do
    ~H"""
    <section id="usage-stops" aria-label="Tools" class="@container mt-6 grid grid-cols-1 gap-2">
      <.failure
        :if={@here.failed}
        id="usage-tools-failed"
        failure={problem("Adding up the tools", @here.failed)}
      >
        Could not add up the tools.
        <:retry><.button id="usage-tools-again" size="sm" phx-click="again">Retry</.button></:retry>
      </.failure>
      <.tools :if={@here.ok? && @here.result[:tools]} tools={@here.result.tools} pre="usage-" />
      <%= for {name, part} <- Enum.sort(@linked) do %>
        <.tools
          :if={part.summary && part.summary.tools}
          tools={part.summary.tools}
          pre={"usage-on-" <> machine_key(name) <> "-"}
          machine={name}
        />
        <p
          :if={note = stops_note(name, part)}
          id={"usage-tools-note-" <> machine_key(name)}
          class="flex flex-wrap items-center gap-2 px-1 text-body-sm text-graphite"
        >
          {note}
          <.button
            :if={part.note && !part.silent}
            size="sm"
            phx-click="ask_machine"
            phx-value-machine={name}
          >
            Try again
          </.button>
        </p>
      <% end %>
    </section>
    """
  end

  defp stops_note(_name, %{note: "" <> _ = note}), do: note

  defp stops_note(name, %{summary: %{tools: nil}}),
    do: "#{name} needs an update before it shows its tools for this time."

  defp stops_note(_name, _part), do: nil

  attr :tools, :map, required: true
  attr :pre, :string, required: true
  attr :machine, :string, default: nil

  # What the tools did (ontic.web.shell.req.usage_tools), folded to one line that says how
  # often agents stopped for the owner. Each tool opens what else is known of it.
  defp tools(assigns) do
    ~H"""
    <section
      :if={@tools.rows != []}
      id={@pre <> "tools"}
      class="overflow-hidden rounded-xl border border-line bg-raised"
    >
      <.disclosure_button
        id={@pre <> "tools-toggle"}
        controls={@pre <> "tools-rows"}
        class={tool_button("py-3")}
      >
        <span class="grid min-w-0 flex-1 gap-0.5">
          <span class="flex min-w-0 items-center gap-2 text-body-sm font-semibold text-ink">
            Tools <.instance_tag :if={@machine} name={@machine} variant={:pill} />
          </span>
          <span class="text-meta font-regular whitespace-normal text-graphite">
            {if @machine, do: calls_line(@tools), else: stops_line(@tools)}
          </span>
        </span>
        <.tool_chevron />
      </.disclosure_button>
      <div id={@pre <> "tools-rows"} class="hidden border-t border-line">
        <p
          :if={@tools.from}
          id={@pre <> "tools-from"}
          class="border-b border-line px-4 py-2.5 text-meta text-graphite"
        >
          Counted since {Stamp.stamp(@tools.from)}.
        </p>
        <ul class="divide-y divide-line">
          <li :for={row <- @tools.rows} :key={row.tool} data-tool={row.tool}>
            <.disclosure_button
              id={tool_id(@pre, row)}
              controls={tool_id(@pre, row) <> "-more"}
              display="grid"
              class={tool_button("py-2.5")}
            >
              <span class="flex min-w-0 flex-1 flex-col gap-0.5 @xl:flex-row @xl:items-baseline @xl:gap-4">
                <span class="min-w-0 flex-1 truncate text-body-sm font-semibold text-ink">
                  {tool_name(row.tool)}
                </span>
                <span class="flex gap-x-3 text-meta font-regular tabular-nums @xl:contents @xl:text-body-sm">
                  <span class="text-ink-2 @xl:w-24 @xl:shrink-0 @xl:text-right">
                    {counted(row.calls, "call")}
                  </span>
                  <span class={[
                    "@xl:w-36 @xl:shrink-0 @xl:text-right",
                    if(row.asked > 0, do: "text-ink", else: "text-graphite")
                  ]}>
                    {if row.asked > 0, do: "Stopped #{times(row.asked)}", else: "Never stopped"}
                  </span>
                </span>
              </span>
              <.tool_chevron />
            </.disclosure_button>
            <dl
              id={tool_id(@pre, row) <> "-more"}
              class="hidden grid-cols-2 gap-px border-t border-line bg-line @xl:grid-cols-4"
            >
              <.total label="Failed" value={count(row.failed)} small />
              <.total label="Denied" value={count(row.denied)} small />
              <.total label="Time in calls" value={Activity.duration(row.ms)} small />
              <.total label="Waited for you" value={Activity.duration(row.waited_ms)} small />
            </dl>
          </li>
        </ul>
      </div>
    </section>
    """
  end

  defp tool_button(padding),
    do: [
      "group h-auto! min-h-(--o-row) w-full justify-start gap-3 rounded-none! px-4 text-left hover:bg-hover",
      padding
    ]

  defp tool_chevron(assigns) do
    ~H"""
    <.icon
      name="hero-chevron-right-mini"
      class="size-4 shrink-0 text-icon transition-transform duration-(--o-dur-fast) group-aria-expanded:rotate-90"
    />
    """
  end

  defp tool_id(pre, row), do: pre <> "tool-" <> Base.url_encode64(row.tool, padding: false)

  defp stops_line(%{asked: 0}), do: "Agents never stopped for you."

  defp stops_line(%{asked: asked, waited_ms: ms}),
    do: "Agents stopped for you #{times(asked)}, #{Activity.duration(ms)} in all."

  # What a linked machine's tools did in all.
  defp calls_line(%{rows: rows, asked: asked}) do
    sum = fn key -> rows |> Enum.map(&Map.fetch!(&1, key)) |> Enum.sum() end
    stops = if asked == 0, do: "Never stopped for you", else: "Stopped for you #{times(asked)}"

    "#{counted(sum.(:calls), "call")}, #{count(sum.(:failed))} failed. " <>
      "#{stops}, #{count(sum.(:denied))} denied."
  end

  defp times(1), do: "once"
  defp times(n), do: "#{count(n)} times"

  defp counted(1, thing), do: "1 " <> thing
  defp counted(n, thing), do: "#{count(n)} #{thing}s"

  # A tool of a server reads with the server's name before it.
  defp tool_name(tool) do
    case String.split(tool, "__", parts: 3) do
      ["mcp", server, name] ->
        "#{Activity.service(server)}: #{String.replace_prefix(name, server <> "_", "")}"

      _own ->
        tool
    end
  end

  attr :pauses, :list, required: true
  attr :notes, :list, required: true, doc: "why a linked machine's are not here"
  attr :failed, :any, required: true

  # When a login ran out of quota and its agent had to wait, folded to one line.
  defp pauses(assigns) do
    ~H"""
    <section
      id="usage-pauses"
      aria-label="Quota pauses"
      class="mt-5 overflow-hidden rounded-xl border border-line bg-raised"
    >
      <.disclosure_button
        id="usage-pauses-toggle"
        controls="usage-pauses-rows"
        class={tool_button("py-3")}
      >
        <span class="grid min-w-0 flex-1 gap-0.5">
          <span class="text-body-sm font-semibold text-ink">Quota pauses</span>
          <span class="text-meta font-regular whitespace-normal text-graphite">
            {pauses_line(@pauses, @failed)}
          </span>
        </span>
        <.tool_chevron />
      </.disclosure_button>
      <div id="usage-pauses-rows" class="hidden border-t border-line">
        <p :for={note <- @notes} class="border-b border-line px-4 py-2.5 text-meta text-graphite">
          {note}
        </p>
        <p :if={@pauses == []} id="usage-pauses-empty" class="px-4 py-2.5 text-body-sm text-graphite">
          No agent had to wait for quota.
        </p>
        <ul :if={@pauses != []} class="divide-y divide-line">
          <li :for={pause <- @pauses}>
            <.link
              navigate={pause[:path] || "/sessions/" <> pause.id}
              id={"usage-pause-" <> pause.id}
              data-state={if(pause.cleared?, do: "cleared", else: "paused")}
              class="flex min-h-(--o-row-lg) flex-col gap-1 px-4 py-2.5 hover:bg-hover"
            >
              <span class="flex min-w-0 flex-1 flex-wrap items-center gap-x-2 gap-y-1">
                <span class="flex min-w-0 items-center gap-2">
                  <.agent_mark mark={pause.mark} size={20} />
                  <span class="text-body-sm font-semibold break-words text-ink">
                    {pause.agent || "Unknown agent"}
                  </span>
                </span>
                <span :if={pause.harness} aria-hidden="true" class="text-graphite">·</span>
                <.harness_name :if={pause.harness} harness={pause.harness} />
                <.profile_tag :if={pause.profile} profile={pause.profile} domain={pause.domain} />
                <.instance_tag :if={pause[:machine]} name={pause.machine} variant={:pill} />
                <.lamp :if={pause.cleared?} kind="done" variant={:text} class="sm:ml-auto">
                  Cleared
                </.lamp>
                <.lamp :if={!pause.cleared?} kind="quiet" variant={:pill} class="sm:ml-auto">
                  Paused
                </.lamp>
              </span>
              <span class="text-meta text-graphite">
                Paused {Stamp.at(pause.ended_at)}{reset_after(pause)}
              </span>
            </.link>
          </li>
        </ul>
      </div>
    </section>
    """
  end

  defp pauses_line(_pauses, failed) when failed != nil, do: "Could not be read."
  defp pauses_line([], _failed), do: "None in the last 30 days"
  defp pauses_line(pauses, _failed), do: "#{length(pauses)} in the last 30 days"

  defp notes(linked), do: for({_name, %{note: "" <> _ = note}} <- Enum.sort(linked), do: note)

  # True while Refresh limits (or the first read) is measuring.
  defp checking?(%AsyncResult{loading: loading}), do: loading not in [nil, false]

  # The oldest check among the profiles read, so the head never claims
  # fresher limits than the page shows.
  defp checked_at(%AsyncResult{ok?: true, result: harnesses}) do
    harnesses
    |> Enum.flat_map(& &1.profiles)
    |> Enum.map(& &1.fetched_at)
    |> Enum.reject(&is_nil/1)
    |> Enum.min(DateTime, fn -> nil end)
  end

  defp checked_at(_windows), do: nil

  defp signed_in(profiles), do: Enum.reject(profiles, &signed_out?/1)
  defp signed_out(profiles), do: Enum.filter(profiles, &signed_out?/1)
  defp signed_out?(profile), do: profile.error != nil and profile.windows == []

  # Every quota window that reports a percent, with its profile's names.
  defp measured(harnesses) do
    for entry <- harnesses,
        profile <- entry.profiles,
        window <- Usage.limits(profile),
        window.state in [:ok, :blocked] and is_number(window.used) do
      Map.merge(window, Map.take(profile, [:harness, :profile, :domain, :machine]))
    end
  end

  ## Words

  defp window_id(id, %{limit: "Third-party", window: name}), do: id <> "-third-party-" <> name
  defp window_id(id, %{limit: "default"} = window), do: id <> "-" <> window.window

  defp window_id(id, window),
    do: id <> "-" <> Base.url_encode64(window.limit, padding: false) <> "-" <> window.window

  defp window_title(%{limit: "default"} = w), do: window_name(w.window)

  defp window_title(w) do
    if String.downcase(to_string(w.limit)) == String.downcase(to_string(w.window)) do
      window_name(w.window)
    else
      w.limit <> " · " <> window_name(w.window)
    end
  end

  defp window_name("5h"), do: "5 hours"
  defp window_name("7d"), do: "7 days"
  defp window_name(other), do: sentence(other)

  defp span_name("5h"), do: "the 5 hours"
  defp span_name("7d"), do: "the week"
  defp span_name(_other), do: "the time"

  defp closest_row_id(profile, window),
    do:
      "usage-closest-" <>
        window_id(
          InstancesComponents.profile_key(profile.harness, profile.profile) <> on(profile),
          window
        )

  defp used_words(%{state: :inactive}), do: "Not started"
  defp used_words(%{state: :error}), do: "Could not read"

  defp used_words(window) do
    case Pace.percent(window) do
      nil -> "Not reported"
      percent -> "#{percent}% used"
    end
  end

  # Under a window's meter: how much of it has gone and when it resets,
  # "21% of the week gone · resets Thu 9:00 AM". The percent used sits once,
  # above the meter. Where the line is short it breaks before "resets".
  defp window_line(%{state: :inactive}), do: "Starts with the next turn"

  defp window_line(window) do
    case gone_and_reset(window) do
      [] -> "No reset time reported"
      [first | rest] -> Enum.join([sentence(first) | rest], " · ")
    end
  end

  defp gone_and_reset(window) do
    gone =
      if is_number(window.elapsed),
        do: "#{round(window.elapsed)}% of #{span_name(window.window)} gone"

    reset =
      with %DateTime{} = at <- window.ends_at,
           do: String.replace("resets " <> Stamp.stamp(at), " ", "\u00A0")

    Enum.reject([gone, reset], &is_nil/1)
  end

  defp reset_after(%{reset_at: %DateTime{} = at, cleared?: true}), do: ", reset " <> Stamp.at(at)
  defp reset_after(%{reset_at: %DateTime{} = at}), do: ", resets " <> Stamp.at(at)
  defp reset_after(_pause), do: ""

  defp sentence(""), do: ""

  defp sentence(text) do
    text = text |> String.split(" (", parts: 2) |> hd()
    {first, rest} = String.split_at(text, 1)
    String.upcase(first) <> rest
  end

  # The unit is picked after rounding, so nothing reads 1000k or 1000.0M.
  defp count(n) when n < 10_000, do: Integer.to_string(n)

  defp count(n) do
    cond do
      round(n / 1_000) < 1_000 -> "#{round(n / 1_000)}k"
      round(n / 100_000) < 10_000 -> decimals(n / 1_000_000, 1) <> "M"
      true -> decimals(n / 1_000_000_000, 2) <> "B"
    end
  end

  defp decimals(n, places), do: :erlang.float_to_binary(n / 1, decimals: places)

  defp dom_id(profile),
    do: InstancesComponents.usage_anchor(profile.harness, profile.profile) <> on(profile)

  defp on(%{machine: machine}) when is_binary(machine), do: "-on-" <> machine_key(machine)
  defp on(_here), do: ""

  defp machine_key(name), do: Base.encode16(name, case: :lower)

  defp problem(what, reason) do
    Diagnose.failure(
      what: what,
      error: if(is_binary(reason), do: reason, else: inspect(reason)),
      at: DateTime.utc_now(),
      modules: ["Ontic.Usage", "Ontic.Usage.Summary", "OnticWeb.UsageLive"],
      page: "/usage"
    )
  end
end
