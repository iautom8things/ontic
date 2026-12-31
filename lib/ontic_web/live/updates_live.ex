defmodule OnticWeb.UpdatesLive do
  use OnticWeb, :live_view

  import OnticWeb.ShellComponents,
    only: [lamp: 1, linked_machines: 0, not_listed: 1, page_head: 1, settings_page: 1]

  require Logger
  alias Ontic.{Stamp, Updates}
  alias Ontic.Fleet.{Remote, Store}
  alias Ontic.Updates.Nightlies
  alias OnticWeb.{BuildLinks, Paths, UpdateComponents}

  @steps [
    waiting_for_quiet: "Wait for quiet",
    building: "Run checks and build",
    restarting: "Restart",
    verifying: "Verify",
    updated: "Updated"
  ]

  @impl Phoenix.LiveView
  def mount(_, _, socket) do
    snapshot = if connected?(socket), do: Updates.watch(), else: Updates.snapshot()
    machine = if connected?(socket), do: Updates.Machine.watch(), else: Updates.Machine.status()

    {:ok,
     socket
     |> assign(linked: linked())
     |> assign(machine_update: machine, builds: [], builds_error: nil, reading_builds: false)
     |> assign(asked: nil)
     |> put_snapshot(snapshot)
     |> put_builds(machine && Nightlies.known())
     |> read_builds()}
  end

  # The build that a link names, such as one in an agent's message.
  @impl Phoenix.LiveView
  def handle_params(params, _uri, socket) do
    asked =
      with "" <> text <- params["build"], [version] <- BuildLinks.keys(text) do
        {version, Enum.find(Nightlies.known(), &(&1.version == version))}
      else
        _none -> nil
      end

    {:noreply, assign(socket, :asked, asked)}
  end

  @impl Phoenix.LiveView
  def handle_event("check", _, socket) do
    Updates.check()
    {:noreply, socket}
  end

  def handle_event("apply", %{"target" => id}, socket) do
    Updates.apply_update(id)
    {:noreply, socket}
  end

  def handle_event("machine-update", params, socket),
    do: {:noreply, UpdateComponents.take(socket, params)}

  def handle_event("retry-builds", _, socket), do: {:noreply, read_builds(socket)}

  @impl Phoenix.LiveView
  def handle_info({:updates, snapshot}, socket), do: {:noreply, put_snapshot(socket, snapshot)}

  def handle_info({:machine_update, status}, socket),
    do:
      {:noreply,
       socket |> assign(:machine_update, status) |> put_builds(Nightlies.known()) |> read_builds()}

  # The page hears nothing more until Ontic is back, so it shows the step that comes now.
  def handle_info({:restarting, true}, %{assigns: %{update: %{phase: :building}}} = socket),
    do: {:noreply, put_snapshot(socket, %{socket.assigns.update | phase: :restarting})}

  def handle_info(:fleet_refreshed, socket), do: {:noreply, assign(socket, linked: linked())}

  # Home's list changed, which the shell has drawn already.
  def handle_info(_message, socket), do: {:noreply, socket}

  # Offline, the page keeps what this machine already read, and says why there is no more.
  @impl Phoenix.LiveView
  def handle_async(:builds, {:ok, {:ok, builds}}, socket),
    do:
      {:noreply, socket |> assign(builds_error: nil, reading_builds: false) |> put_builds(builds)}

  def handle_async(:builds, {:ok, {:error, error}}, socket),
    do: {:noreply, assign(socket, builds_error: error, reading_builds: false)}

  def handle_async(:builds, {:exit, reason}, socket) do
    Logger.error("Reading what the builds changed stopped: " <> Exception.format_exit(reason))
    {:noreply, assign(socket, builds_error: :stopped, reading_builds: false)}
  end

  defp here, do: if(Paths.framed?(), do: Ontic.Instances.name(), else: "This machine")

  # A frame shows no third machine.
  defp others, do: if(Paths.framed?(), do: [], else: linked_machines())

  # The linked machines whose updater says how it stands, each with the builds that wait there or
  # came last, as far as this machine has read about them.
  defp linked do
    known = Nightlies.known()

    for peer <- if(Paths.framed?(), do: [], else: Store.list()), status = Remote.updates(peer) do
      %{peer: peer, status: status, builds: Nightlies.shown(known, status)}
    end
  end

  defp read_builds(%{assigns: %{machine_update: status}} = socket) do
    if status && connected?(socket),
      do:
        socket
        |> assign(:reading_builds, true)
        |> start_async(:builds, fn -> Nightlies.refresh(status) end),
      else: socket
  end

  defp put_builds(%{assigns: %{machine_update: nil}} = socket, _builds), do: socket

  defp put_builds(%{assigns: %{machine_update: status}} = socket, builds),
    do: assign(socket, :builds, Nightlies.shown(builds, status))

  defp put_snapshot(socket, snapshot) do
    socket
    |> assign(:update, snapshot)
    |> assign(:build, snapshot.current)
    |> assign(:steps, @steps)
    |> assign(:history, Updates.changelog(snapshot))
  end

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
      <.settings_page id="updates-page" active={@nav_active}>
        <.page_head crumbs={@crumbs} show_current_crumb={false} />
        <div class="grid min-w-0 max-w-(--o-layout-object) gap-5">
          <section
            :if={@asked}
            id="asked-build"
            aria-label={"Build " <> elem(@asked, 0)}
            class="rounded-xl border border-line bg-raised p-4 desk:p-5"
          >
            <.build
              :if={build = elem(@asked, 1)}
              place={if {:waiting, build} in @builds, do: :waiting}
              build={build}
            />
            <p :if={!elem(@asked, 1)} class="text-body-sm text-ink-2">
              {here()} has no list of what build {elem(@asked, 0)} changed.
            </p>
          </section>
          <section
            :if={@machine_update}
            id="machine-updates"
            aria-live="polite"
            class="rounded-xl border border-line bg-raised"
          >
            <UpdateComponents.update_row
              id="machine-update"
              name={Ontic.Instances.name()}
              status={@machine_update}
              check
            />
          </section>
          <section
            :if={!@machine_update}
            id="update-status"
            data-phase={@update.phase}
            aria-live="polite"
            class="grid gap-4 rounded-xl border border-line bg-raised p-4 desk:p-5"
          >
            <div class="flex flex-wrap items-center justify-between gap-2">
              <h2 class="text-lead font-semibold text-ink">Ontic {@build.version}</h2>
              <.lamp kind={tone(@update)}>{status(@update)}</.lamp>
            </div>
            <p class="flex flex-wrap gap-x-2 text-meta text-graphite">
              <span>{if @build.mode == :source, do: "Source", else: "Starter"}</span>
              <code title={@build.full_sha}>{@build.sha}</code>
              <span :if={@build.built_at}>· Built {Stamp.stamp(@build.built_at)}</span>
            </p>
            <div class="flex flex-wrap items-center justify-between gap-2 border-t border-line pt-3">
              <p class="text-meta text-graphite">
                {if @update.checked_at,
                  do: "Checked " <> Stamp.at(@update.checked_at),
                  else: "No checks yet"}
              </p>
              <.button
                id="check-updates"
                intent={:secondary}
                phx-click="check"
                disabled={Updates.active?(@update)}
              >
                <.icon name="hero-arrow-path-mini" class="size-4" /> Check for updates
              </.button>
            </div>
            <.failure
              :if={@update.error}
              id="update-failure"
              failure={
                Ontic.Diagnose.failure(
                  what: "Update failed",
                  error: message(@update.error),
                  modules: ["Ontic.Updates"]
                )
              }
            >
              {message(@update.error)}
            </.failure>
          </section>

          <.object_card :if={@update.target && !@machine_update} id="update-target">
            <:mark><.icon name="hero-arrow-down-tray" class="size-5 text-icon" /></:mark>
            <:title>
              <h2 class="text-body font-semibold text-ink">
                {if @build.mode == :source, do: "Build", else: "Ontic"} {@update.target.label}
              </h2>
              <p :if={@update.quiet} id="update-quiet" class="text-meta text-graphite">
                {quiet(@update.quiet)}
              </p>
            </:title>
            <:actions
              :if={@update.phase == :available && @update.quiet}
              id="apply-update"
              intent={:primary}
              phx-click="apply"
              phx-value-target={@update.target.id}
            >
              {if @update.quiet.quiet, do: "Update now", else: "Update when quiet"}
            </:actions>
          </.object_card>

          <ol
            :if={!@machine_update && Keyword.has_key?(@steps, @update.phase)}
            id="update-progress"
            class="flex flex-wrap gap-x-4 gap-y-2"
          >
            <li :for={{phase, label} <- @steps} aria-current={phase == @update.phase && "step"}>
              <.lamp variant={:text} kind={step(@steps, phase, @update.phase)}>{label}</.lamp>
            </li>
          </ol>

          <section
            :if={@linked != []}
            id="linked-updates"
            aria-labelledby="linked-updates-title"
            class="grid min-w-0 gap-2"
          >
            <h2 id="linked-updates-title" class="px-1 text-meta font-semibold text-graphite">
              Linked machines
            </h2>
            <div class="divide-y divide-line rounded-xl border border-line bg-raised">
              <div :for={%{peer: peer} = row <- @linked}>
                <UpdateComponents.update_row
                  id={"peer-update-" <> peer.name}
                  name={peer.name}
                  machine={peer.name}
                  down={Remote.down?(peer)}
                  here={Remote.updates_from_here?(peer)}
                  status={row.status}
                />
                <details
                  :if={row.builds != []}
                  id={"peer-builds-" <> peer.name}
                  class="border-t border-line px-4 py-1"
                >
                  <summary class="min-h-(--o-hit) cursor-pointer py-3 text-meta font-semibold text-ink-2">
                    What changed on {peer.name}
                  </summary>
                  <div class="grid gap-4 pb-3">
                    <.build :for={{place, build} <- row.builds} place={place} build={build} />
                  </div>
                </details>
              </div>
            </div>
          </section>

          <.not_listed
            id="updates-not-listed"
            what="Updates"
            machines={others() -- Enum.map(@linked, & &1.peer.name)}
          />

          <section id="changelog" class="grid min-w-0 gap-3">
            <h2 class="text-lead font-semibold text-ink">Changelog</h2>
            <div
              :if={@builds_error}
              class="rounded-xl border border-line bg-raised p-4 desk:p-5"
            >
              <.failure
                id="builds-failure"
                failure={
                  Ontic.Diagnose.failure(
                    what: "The list of new builds could not be read",
                    error: builds_message(@builds_error),
                    modules: ["Ontic.Updates.Nightlies"]
                  )
                }
              >
                <:title>The newest builds are missing here</:title>
                {builds_message(@builds_error)}
                <:retry>
                  <.button
                    id="retry-builds"
                    type="button"
                    size="sm"
                    phx-click="retry-builds"
                    disabled={@reading_builds}
                  >
                    {if @reading_builds, do: "Reading", else: "Retry"}
                  </.button>
                </:retry>
              </.failure>
            </div>
            <article
              :for={{place, build} <- @builds}
              id={"build-" <> String.replace(build.version, ".", "-")}
              class="grid min-w-0 gap-3 rounded-xl border border-line bg-raised p-4 desk:p-5"
            >
              <.build place={place} build={build} />
            </article>
            <article
              :for={section <- @history}
              class="grid min-w-0 gap-3 rounded-xl border border-line bg-raised p-4 desk:p-5"
            >
              <h3 class="text-body font-semibold text-ink">{section.title}</h3>
              <div :for={group <- section.groups} class="grid gap-2">
                <h4 :if={group.title} class="text-meta font-semibold text-graphite">{group.title}</h4>
                <ul class="grid list-disc gap-2 pl-5 text-body-sm wrap-anywhere text-ink-2 marker:text-graphite">
                  <li :for={item <- group.items}>{item}</li>
                </ul>
              </div>
            </article>
          </section>
        </div>
      </.settings_page>
    </Layouts.app>
    """
  end

  defp builds_message({:limit, nil}),
    do: "GitHub takes no more requests from your network for now. Try again in an hour."

  defp builds_message({:limit, at}),
    do: "GitHub takes no more requests from your network until #{Stamp.clock(at)}."

  defp builds_message({:status, status}),
    do: "GitHub answered with error #{status}. Try again in a few minutes."

  defp builds_message(:connection),
    do: "Ontic could not connect to GitHub. Check this machine’s connection and try again."

  defp builds_message(:empty), do: "GitHub lists no builds of Ontic."

  defp builds_message(:file),
    do: "Ontic could not save the list on this machine. Check that its disk has space."

  defp builds_message(:stopped), do: "Reading the list from GitHub stopped early. Try again."

  defp grouped(changes) do
    for title <- ["New", "Fixed", "Other"],
        [_ | _] = changes <- [Enum.filter(changes, &(&1.group == title))],
        do: {title, changes}
  end

  defp step(_, phase, phase), do: "live"

  defp step(steps, phase, current) do
    if phase in Enum.take_while(Keyword.keys(steps), &(&1 != current)), do: "done", else: "quiet"
  end

  defp tone(%{phase: :idle, checked_at: nil}), do: "quiet"
  defp tone(%{phase: phase}) when phase in [:updated, :idle], do: "done"
  defp tone(%{phase: phase}) when phase in [:failed, :waiting_for_quiet], do: "quiet"
  defp tone(_), do: "live"

  defp status(%{phase: :idle, checked_at: nil}), do: "Installed"

  defp status(%{phase: phase}) do
    Map.fetch!(
      %{
        idle: "Up to date",
        checking: "Checking",
        available: "Update available",
        waiting_for_quiet: "Waiting for quiet",
        building: "Preparing update",
        verifying: "Verifying",
        restarting: "Restarting",
        rolling_back: "Restoring previous build",
        updated: "Updated",
        failed: "Update paused"
      },
      phase
    )
  end

  defp quiet(%{quiet: true}), do: "Ready to update now"

  defp quiet(report) do
    Enum.join(
      report.waiting_on ++
        if(report.acceptance_running, do: ["Acceptance run in progress"], else: []),
      " · "
    ) <> ". Ontic will restart once quiet."
  end

  defp message(:rolled_back), do: "The update failed. Ontic restored the previous build."

  defp message(:no_bundle),
    do: "Place a signed update in this machine’s update folder, then check again."

  defp message(:manifest), do: "Ontic couldn’t verify the update for this machine."

  defp message(:controller),
    do: "Run bin/ontic-ship install-controller once in the source checkout, then check again."

  defp message(:branch), do: "Switch the source checkout to main, then check again."
  defp message(:dirty), do: "Commit or stash changes to tracked files, then check again."

  defp message(:source),
    do:
      "Couldn’t compare this build with the source repository. Check the connection and try again."

  defp message(:handoff),
    do: "Couldn’t start the update. Check the deployment controller and the local checkout."

  defp message(:timeout), do: "The update check timed out. Try again."

  defp message(_),
    do: "Ontic couldn’t confirm the update. Check the deployment log before trying again."

  attr :place, :atom, required: true, doc: ":waiting for one that is not installed yet"
  attr :build, :map, required: true

  # One build with what it changed.
  defp build(assigns) do
    ~H"""
    <div class="grid min-w-0 gap-3">
      <div class="flex flex-wrap items-center gap-x-3 gap-y-1">
        <h3 class="text-body font-semibold text-ink">{@build.version}</h3>
        <span :if={@build.at} class="text-meta text-graphite">{Stamp.stamp(@build.at)}</span>
        <.lamp :if={@place == :waiting} kind="quiet" variant={:text}>Not installed yet</.lamp>
      </div>
      <div :for={{title, changes} <- grouped(@build.changes)} class="grid gap-2">
        <h4 class="text-meta font-semibold text-graphite">{title}</h4>
        <ul class="grid list-disc gap-2 pl-5 text-body-sm wrap-anywhere text-ink-2 marker:text-graphite">
          <li :for={change <- changes}>
            <a
              href={change.url}
              target="_blank"
              rel="noopener"
              class="underline decoration-line-strong underline-offset-2 hover:text-ink"
            >
              {change.text}
            </a>
          </li>
        </ul>
      </div>
    </div>
    """
  end
end
