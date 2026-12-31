defmodule OnticWeb.InstancesComponents do
  @moduledoc """
  The tabs of /instances (ontic.web.shell.req.instances_page): Machines,
  Profiles, Skills and MCP, each drawn from an `Ontic.HostCatalog`
  snapshot, the mcpd poller's status, the canary cache, agent-usage's
  limits and the peers' snapshots. Nothing here reads or writes a host
  file; the settings sheets under OnticWeb.InstancesLive do.
  """
  use OnticWeb, :html

  import OnticWeb.ProgramSwitch
  import OnticWeb.ShellComponents, only: [lamp: 1, badge: 1]

  alias Ontic.Agents.{Icon, Presence}
  alias Ontic.{Diagnose, Domains, Stamp}
  alias Ontic.Fleet.{Line, Reach, Remote}
  alias Ontic.HostCatalog.Transcripts
  alias Ontic.Ops.Capacity.Weight
  alias Ontic.Ops.Kept
  alias Phoenix.LiveView.AsyncResult
  alias OnticWeb.AgentLive.Grid
  alias OnticWeb.{HostMeters, Paths, ThreadComponents}

  @harnesses [:claude, :codex, :antigravity, :grok]
  @base "/instances"

  @doc "The path of a tab, with `item` when one is open."
  @spec tab_path(String.t(), String.t() | nil) :: String.t()
  def tab_path(tab, item \\ nil)
  def tab_path("machines", nil), do: @base
  def tab_path(tab, nil), do: @base <> "?" <> URI.encode_query(tab: tab)
  def tab_path(tab, item), do: @base <> "?" <> URI.encode_query(tab: tab, item: item)

  defp section_class,
    do: "border-line max-desk:border-t desk:rounded-xl desk:border desk:bg-raised"

  ## Machines

  @doc """
  The local instance's card: its profile setup, a line that counts its
  profiles and opens the Profiles tab, and mcpd, with Check now. Under it, the other
  machines in peers.json (`Ontic.Fleet.Store`), each a row with its domains,
  its state and when Ontic last reached it, that opens its drawer with
  `?item=<name>`.
  """
  attr :framed?, :boolean,
    default: false,
    doc: "it stands in a frame on a linked machine, so it is the card alone and says its name"

  attr :instance, :map, required: true
  attr :local_build, :map, default: nil
  attr :update, :map, default: nil, doc: "what this machine's updater says, nil without one"
  attr :local_workers, :integer, default: 0
  attr :local_flows, :integer, default: 0
  attr :host, :map, required: true
  attr :mcpd, :any, required: true
  attr :peers, :list, default: []
  attr :outbox, :list, default: []
  attr :remote_watches, :list, default: []
  attr :weight, :atom, default: nil, doc: "how strong the owner says this machine is"
  attr :item, :string, default: nil
  attr :github, :list, default: [], doc: "the GitHub account of each domain here"
  attr :linking?, :boolean, default: false, doc: "the link sheet is open in the drawer's place"
  attr :problem, :string, default: nil, doc: "the failing peer whose popover is open"
  attr :now, :any, default: nil

  attr :checking, :any,
    default: MapSet.new(),
    doc: "the linked machines that check themselves now"

  def machines(assigns) do
    assigns =
      assign(assigns,
        local_build: assigns.local_build || Remote.local_build(),
        open: assigns.item && Enum.find(assigns.peers, &(&1.name == assigns.item)),
        problem_peer:
          assigns.problem &&
            Enum.find(assigns.peers, &(&1.name == assigns.problem and failing?(&1))),
        now: assigns.now || DateTime.utc_now(),
        peer_updates:
          for(peer <- assigns.peers, status = Remote.updates(peer), do: {peer, status}),
        daemon: daemon(assigns.host, assigns.mcpd),
        harness_profiles:
          for(
            harness <- @harnesses,
            names = Map.get(assigns.host.profiles, harness, []),
            names != [],
            do: {harness, names}
          )
      )

    assigns =
      assign(assigns,
        profile_count: Enum.sum_by(assigns.harness_profiles, fn {_h, names} -> length(names) end)
      )

    ~H"""
    <article id="local-instance" class={section_class()}>
      <header class="flex flex-wrap items-center gap-x-3 gap-y-2 py-4 desk:px-4">
        <.icon name="hero-computer-desktop" class="size-6 shrink-0 text-icon" />
        <div class="min-w-0 grow basis-44">
          <h2 class="text-title font-semibold wrap-anywhere text-ink">{@instance.name}</h2>
          <div class="mt-1 flex flex-wrap items-center gap-x-3 gap-y-1">
            <span
              :if={@instance.self and not @framed?}
              id="instance-local-label"
              class="text-meta text-graphite"
            >
              This machine
            </span>
            <span
              :if={@local_build && @local_build.sha}
              id="instance-local-build"
              class="text-meta text-graphite"
            >
              Build <span class="font-mono text-ink-2">{@local_build.sha}</span>
            </span>
            <.domain_tag :for={domain <- @instance.domains} domain={domain} />
          </div>
        </div>
        <.button
          id="check-now"
          intent={:secondary}
          size="sm"
          phx-click="check-now"
          disabled={@host.scanning?}
        >
          <.icon name="hero-arrow-path-mini" class="size-4" /> Check now
        </.button>
      </header>
      <dl class="divide-y divide-line border-t border-line">
        <.fact_row id="instance-topology" label="Setup">
          <%= cond do %>
            <% @host.checked_at == nil -> %>
              <span class="text-graphite">Not checked yet</span>
            <% @host.profileless? -> %>
              Profileless
            <% true -> %>
              Multi-profile
          <% end %>
        </.fact_row>
        <.fact_row id="instance-profiles" label="Profiles">
          <span :if={@host.checked_at == nil} class="text-graphite">Not checked yet</span>
          <span
            :if={@host.checked_at != nil and @harness_profiles == []}
            class="text-graphite"
          >
            None found on {Paths.this_machine()}
          </span>
          <.link
            :if={@harness_profiles != []}
            patch={tab_path("profiles")}
            id="instance-profiles-link"
            aria-label={profiles_label(@profile_count, @harness_profiles)}
            class="group -my-1 inline-flex min-h-(--o-hit) items-center gap-2 rounded-md text-body-sm text-ink hover:underline desk:min-h-(--o-control-sm)"
          >
            {@profile_count} {plural(@profile_count, "profile", "profiles")} on
            <span class="inline-flex items-center gap-1.5">
              <.harness_mark :for={{harness, _names} <- @harness_profiles} harness={harness} />
            </span>
            <.icon
              name="hero-chevron-right-mini"
              class="size-4 shrink-0 text-icon transition-transform duration-(--o-dur-fast) group-hover:translate-x-0.5"
            />
          </.link>
        </.fact_row>
        <.fact_row id="instance-mcpd" label="mcpd">
          <.daemon_lamp daemon={@daemon} id="instance-mcpd-lamp" />
        </.fact_row>
        <.fact_row id="instance-github" label="GitHub">
          <div class="flex flex-wrap items-center justify-between gap-2">
            <ul class="flex min-w-0 flex-wrap items-center gap-x-4 gap-y-1">
              <li
                :for={{domain, login} <- @github}
                id={"instance-github-#{domain}"}
                class="flex min-w-0 items-center gap-2"
              >
                <.domain_tag domain={domain} />
                <span class={["min-w-0 break-words", login == nil && "text-graphite"]}>
                  {login || "No account"}
                </span>
              </li>
            </ul>
            <.button
              id="instance-github-change"
              intent={:tertiary}
              size="sm"
              phx-click="github-accounts"
              aria-label="Change the GitHub accounts"
            >
              Change
            </.button>
          </div>
        </.fact_row>
        <.fact_row :if={@host.transcripts != []} id="instance-transcripts" label="Transcripts">
          <.transcripts findings={@host.transcripts} id="instance-transcripts" />
        </.fact_row>
        <.fact_row id="instance-telemetry" label="Now">
          <.live_component
            module={HostMeters}
            id={HostMeters.id("instances", @instance.name)}
            dom_id="instance-meters"
            machine={@instance.name}
          />
        </.fact_row>
        <.fact_row :if={@peers != []} id="instance-weight" label="Weight">
          <div class="grid grid-cols-1 gap-1.5">
            <.segmented
              id="machine-weight"
              label={"Weight of " <> Paths.this_machine()}
              name="weight"
              value={@weight || :automatic}
              on_pick="machine-weight"
              options={
                for weight <- [:automatic | Weight.all()],
                    do: %{value: weight, label: weight |> Atom.to_string() |> String.capitalize()}
              }
              class="justify-self-start max-desk:grid max-desk:w-full max-desk:grid-cols-2"
            />
          </div>
        </.fact_row>
        <.fact_row id="instance-activity" label="Activity">
          <div class="flex flex-wrap items-center justify-between gap-2">
            <span id="instance-local-counts" class="text-body-sm text-ink-2 tabular-nums">
              {host_counts(@local_workers, @local_flows)}
            </span>
            <.button
              id="instance-local-workers"
              intent={:tertiary}
              size="sm"
              navigate={"/workers?instance=" <> URI.encode(@instance.name)}
            >
              View workers
            </.button>
          </div>
        </.fact_row>
      </dl>
      <footer class="grid grid-cols-1 gap-2 border-t border-line py-3 desk:px-4">
        <.checked host={@host} />
      </footer>
    </article>
    <.around :if={not @framed?} {assigns} />
    """
  end

  # What stands under the card: the updates, the linked machines and what waits for them.
  defp around(assigns) do
    ~H"""
    <section
      :if={@update || @peer_updates != []}
      id="machine-updates"
      aria-labelledby="machine-updates-title"
      class="mt-6 grid grid-cols-1 gap-2"
    >
      <h2 id="machine-updates-title" class="px-1 text-meta font-semibold text-graphite">Updates</h2>
      <div class={["divide-y divide-line", section_class()]}>
        <OnticWeb.UpdateComponents.update_row
          :if={@update}
          id="machine-update"
          name={@instance.name}
          status={@update}
        />
        <OnticWeb.UpdateComponents.update_row
          :for={{peer, status} <- @peer_updates}
          id={"peer-update-" <> peer.name}
          name={peer.name}
          machine={peer.name}
          down={Remote.down?(peer)}
          here={Remote.updates_from_here?(peer)}
          status={status}
        />
      </div>
    </section>
    <section
      id="peer-instances"
      aria-labelledby="peer-instances-title"
      class="mt-6 grid grid-cols-1 gap-2"
    >
      <div class="flex items-center justify-between gap-2 px-1">
        <h2 id="peer-instances-title" class="text-meta font-semibold text-graphite">
          Other machines
        </h2>
        <.button id="link-machine" intent={:secondary} size="sm" phx-click="link-machine">
          <.icon name="hero-plus-mini" class="size-4" /> Link a machine
        </.button>
      </div>
      <p :if={@peers == []} id="peer-instances-empty" class="px-1 text-body-sm text-graphite">
        Link another machine that runs Ontic to see its threads and workers here.
      </p>
      <ul
        :if={@peers != []}
        class={["divide-y divide-line", section_class()]}
      >
        <li :for={peer <- @peers} class="flex min-w-0 flex-wrap items-center">
          <.link
            patch={tab_path("machines", peer.name)}
            id={"peer-instance-" <> peer.name}
            aria-current={if(@open && @open.name == peer.name, do: "true")}
            class={[
              current_bar(:row),
              "group flex min-h-(--o-row-lg) min-w-0 flex-1 items-center gap-3 px-4 py-2.5 hover:bg-hover"
            ]}
          >
            <.icon name="hero-computer-desktop" class="size-5 shrink-0 text-icon" />
            <span class="flex min-w-0 flex-1 flex-col gap-1">
              <span class="flex flex-wrap items-center gap-x-2 gap-y-0.5">
                <span class="truncate text-body-sm font-semibold text-ink">{peer.name}</span>
                <.peer_parity_lamp
                  peer={peer}
                  local_build={@local_build}
                  id={"peer-instance-" <> peer.name <> "-parity"}
                />
              </span>
              <span class="flex flex-wrap items-center gap-x-2 gap-y-1">
                <.domain_tag :for={domain <- peer.allowed_domains} domain={domain} />
                <span
                  :if={one_way?(peer)}
                  id={"peer-instance-" <> peer.name <> "-one-way"}
                  class="text-meta text-graphite"
                >
                  Can't call this machine
                </span>
                <.peer_activity peer={peer} id={"peer-instance-" <> peer.name <> "-activity"} />
                <span
                  :if={peer[:status] == :online and is_map(peer[:snapshot])}
                  id={"peer-instance-" <> peer.name <> "-counts"}
                  class="text-meta text-graphite tabular-nums"
                >
                  {peer_counts_line(peer)}
                </span>
              </span>
              <.follower_lamp peer={peer} id={"peer-instance-" <> peer.name <> "-follower"} />
              <span
                :if={Transcripts.from_snapshot(peer[:snapshot]) != []}
                id={"peer-instance-" <> peer.name <> "-transcripts"}
                class="text-meta text-graphite"
              >
                Set to delete transcripts
              </span>
              <.lamp
                :if={keyless?(peer)}
                kind="turn"
                variant={:text}
                id={"peer-instance-" <> peer.name <> "-keyless"}
                class="narrow:shrink narrow:whitespace-normal"
              >
                {keyless_line(peer)}
              </.lamp>
            </span>
            <.peer_lamp peer={peer} id={"peer-instance-" <> peer.name <> "-lamp"} />
            <.icon
              name="hero-chevron-right-mini"
              class="size-4 shrink-0 text-icon transition-transform duration-(--o-dur-fast) group-hover:translate-x-0.5"
            />
          </.link>
          <.button
            id={"peer-instance-" <> peer.name <> "-workers"}
            intent={:tertiary}
            size="sm"
            navigate={"/workers?instance=" <> URI.encode(peer.name)}
            class="mr-2 shrink-0 max-desk:hidden"
          >
            View workers
          </.button>
          <%!-- Why it fails opens apart from the row's drawer, lit while open. --%>
          <.icon_button
            :if={failing?(peer)}
            id={"peer-instance-" <> peer.name <> "-problem"}
            icon="hero-information-circle"
            label={"What went wrong with " <> peer.name}
            tone={:secondary}
            size="sm"
            expanded={@problem == peer.name}
            phx-click="peer-problem"
            phx-value-name={peer.name}
            aria-controls="peer-problem-sheet"
            class="mr-3"
          />
          <p
            :if={why = Reach.why(peer)}
            id={"peer-instance-" <> peer.name <> "-why"}
            class="basis-full px-4 pb-3 text-meta text-ink-2 wrap-anywhere desk:pl-12"
          >
            {why}
          </p>
        </li>
      </ul>
    </section>
    <.fleet_queue
      :if={@outbox != [] or @remote_watches != [] or @peers != []}
      outbox={@outbox}
      remote_watches={@remote_watches}
      now={@now}
    />
    <.peer_problem :if={@problem_peer} peer={@problem_peer} />
    <.peer_sheet
      :if={@open && !@linking?}
      peer={@open}
      local_build={@local_build}
      now={@now}
      checking={@checking}
    />
    """
  end

  attr :outbox, :list, required: true, doc: "`Ontic.Fleet.Outbox.unsent/0`"
  attr :remote_watches, :list, required: true
  attr :now, :any, required: true

  attr :there, :string,
    default: nil,
    doc: "the linked machine whose queue it is, nil for this one"

  @doc "The messages of a machine that did not arrive yet, and the workers elsewhere it watches."
  def fleet_queue(assigns) do
    ~H"""
    <section
      id="fleet-queue"
      aria-labelledby="fleet-queue-title"
      class="mt-6 grid grid-cols-1 gap-4"
    >
      <div class="grid grid-cols-1 gap-2">
        <h2
          id="fleet-queue-title"
          class="flex items-center gap-2 px-1 text-meta font-semibold text-graphite"
        >
          Peer outbox
          <.badge :if={@outbox != []} tone={:quiet}>{length(@outbox)}</.badge>
        </h2>
        <.empty_state
          :if={@outbox == []}
          id="fleet-outbox-empty"
          icon="hero-paper-airplane"
        >
          No queued, failed or expired cross-machine messages.
        </.empty_state>
        <ul
          :if={@outbox != []}
          id="fleet-outbox-list"
          class={["divide-y divide-line", section_class()]}
        >
          <li
            :for={row <- @outbox}
            id={"outbox-row-" <> row.id}
            data-outbox-status={row.status}
            class="grid min-w-0 grid-cols-1 gap-2 py-3 desk:px-4"
          >
            <div class="flex min-w-0 flex-wrap items-center justify-between gap-2">
              <div class="flex min-w-0 flex-wrap items-center gap-x-2 gap-y-1">
                <.instance_tag name={row.target_instance} />
                <span class="min-w-0 truncate text-body-sm font-semibold text-ink">
                  {row.sender_name || "Agent"} to {row.target_name || row.target_ref}
                </span>
                <.domain_tag :if={row.sender_domain} domain={row.sender_domain} />
              </div>
              <.lamp kind={outbox_lamp_kind(row)} variant={:text} id={"outbox-lamp-" <> row.id}>
                {outbox_status_label(row)}
              </.lamp>
            </div>
            <div class="flex min-w-0 flex-wrap items-center justify-between gap-2 text-caption text-graphite tabular-nums">
              <div class="flex flex-wrap items-center gap-x-3 gap-y-1">
                <span>Queued {Stamp.stamp(row.inserted_at, @now)}</span>
                <span :if={row.attempts > 0}>
                  {row.attempts} {plural(row.attempts, "attempt", "attempts")}
                </span>
                <span :if={row.status == :queued && row.next_attempt_at}>
                  Next try {Stamp.stamp(row.next_attempt_at, @now)}
                </span>
                <span :if={row.status == :queued && row.expires_at}>
                  Expires {Stamp.stamp(row.expires_at, @now)}
                </span>
              </div>
              <div :if={row.status == :queued} class="flex flex-wrap items-center gap-1.5">
                <.button
                  :if={not is_nil(row.next_attempt_at)}
                  id={"outbox-retry-" <> row.id}
                  type="button"
                  size="xs"
                  intent={:secondary}
                  phx-click="retry-outbox"
                  phx-value-id={row.id}
                >
                  Retry
                </.button>
                <.button
                  id={"outbox-cancel-" <> row.id}
                  type="button"
                  size="xs"
                  intent={:tertiary}
                  phx-click="cancel-outbox"
                  phx-value-id={row.id}
                >
                  Cancel
                </.button>
              </div>
            </div>
            <.failure
              :if={outbox_failed?(row)}
              id={"outbox-failure-" <> row.id}
              failure={outbox_failure(row)}
              there={@there}
            >
              {outbox_error_line(row)}
              <:retry :if={row.status == :queued and not is_nil(row.next_attempt_at)}>
                <.button
                  id={"outbox-failure-retry-" <> row.id}
                  type="button"
                  size="xs"
                  intent={:secondary}
                  phx-click="retry-outbox"
                  phx-value-id={row.id}
                >
                  Retry
                </.button>
              </:retry>
            </.failure>
          </li>
        </ul>
      </div>

      <div class="grid grid-cols-1 gap-2">
        <h2
          id="remote-watches-title"
          class="flex items-center gap-2 px-1 text-meta font-semibold text-graphite"
        >
          Remote worker watches
          <.badge :if={@remote_watches != []} tone={:quiet}>{length(@remote_watches)}</.badge>
        </h2>
        <.empty_state
          :if={@remote_watches == []}
          id="remote-watches-empty"
          icon="hero-eye"
        >
          No active remote worker watches.
        </.empty_state>
        <ul
          :if={@remote_watches != []}
          id="remote-watches-list"
          class={["divide-y divide-line", section_class()]}
        >
          <li
            :for={watch <- @remote_watches}
            id={"remote-watch-" <> watch.id}
            class="flex min-w-0 flex-wrap items-center justify-between gap-2 px-4 py-3"
          >
            <div class="flex min-w-0 flex-1 flex-wrap items-center gap-x-2 gap-y-1">
              <.instance_tag name={watch.peer} />
              <span class="font-mono text-body-sm font-semibold text-ink">{watch.ticket_ref}</span>
              <.domain_tag :if={watch.domain} domain={watch.domain} />
              <.lamp
                kind={remote_watch_lamp_kind(watch.last_state)}
                variant={:text}
                id={"remote-watch-lamp-" <> watch.id}
              >
                {remote_watch_state_label(watch.last_state)}
              </.lamp>
              <span class="text-caption text-graphite tabular-nums">
                Updated {Stamp.stamp(watch.updated_at || watch.inserted_at, @now)}
              </span>
            </div>
            <.button
              id={"remote-watch-cancel-" <> watch.id}
              type="button"
              size="xs"
              intent={:tertiary}
              phx-click="cancel-remote-watch"
              phx-value-peer={watch.peer}
              phx-value-ref={watch.ticket_ref}
            >
              Cancel
            </.button>
          </li>
        </ul>
      </div>
    </section>
    """
  end

  defp outbox_lamp_kind(%{status: :failed}), do: "stuck"
  defp outbox_lamp_kind(%{status: :expired}), do: "stuck"
  defp outbox_lamp_kind(%{status: :queued, next_attempt_at: nil}), do: "turn"

  defp outbox_lamp_kind(%{status: :queued, last_error: err}) when is_binary(err) and err != "",
    do: "turn"

  defp outbox_lamp_kind(%{status: :queued}), do: "live"
  defp outbox_lamp_kind(_), do: "quiet"

  defp outbox_status_label(%{status: :failed}), do: "Failed"
  defp outbox_status_label(%{status: :expired}), do: "Expired"
  defp outbox_status_label(%{status: :queued, next_attempt_at: nil}), do: "Needs approval"

  defp outbox_status_label(%{status: :queued, last_error: err}) when is_binary(err) and err != "",
    do: "Retrying"

  defp outbox_status_label(%{status: :queued}), do: "Queued"
  defp outbox_status_label(_), do: "Delivered"

  defp outbox_failed?(%{status: status}) when status in [:failed, :expired], do: true

  defp outbox_failed?(%{status: :queued, last_error: err}) when is_binary(err) and err != "",
    do: true

  defp outbox_failed?(_), do: false

  defp outbox_error_line(%{status: :expired}),
    do: "Message expired after 24 hours without delivery."

  defp outbox_error_line(%{last_error: err}) when is_binary(err) and err != "", do: err
  defp outbox_error_line(_), do: "Message could not be delivered."

  defp outbox_failure(row) do
    Diagnose.failure(
      what: "Delivering cross-machine message to #{row.target_instance}",
      error: outbox_error_line(row),
      at: row.updated_at || row.inserted_at,
      records: [{"peer_outbox", row.id}],
      host: row.target_instance,
      modules: ["Ontic.Fleet.Outbox", "Ontic.Jobs.PeerOutboxDrain", "Ontic.Fleet.Peer"],
      page: "/instances"
    )
  end

  defp remote_watch_lamp_kind(state) when state in ["running", "starting"], do: "live"
  defp remote_watch_lamp_kind("waiting"), do: "turn"
  defp remote_watch_lamp_kind(state) when state in ["failed", "ended_early"], do: "stuck"
  defp remote_watch_lamp_kind(_), do: "quiet"

  defp remote_watch_state_label("running"), do: Presence.word(:working)
  defp remote_watch_state_label("starting"), do: "Starting"
  defp remote_watch_state_label("waiting"), do: Presence.word(:waiting)
  defp remote_watch_state_label("queued"), do: "Queued"
  defp remote_watch_state_label("failed"), do: Presence.word(:stuck)
  defp remote_watch_state_label("ended_early"), do: Presence.word(:stuck)
  defp remote_watch_state_label(_), do: "Watching"

  @doc """
  Whether a peer is failing in a way worth a look: its key was refused,
  it answers but badly, or it is offline with a reason.
  """
  @spec failing?(map()) :: boolean()
  def failing?(%{enabled: false}), do: false
  def failing?(%{status: status}) when status in [:auth_error, :degraded], do: true
  def failing?(%{status: :offline, error: error}) when is_binary(error), do: true
  def failing?(_peer), do: false

  @doc "A peer's state in one word or two, as its lamp reads."
  @spec status_word(map()) :: String.t()
  def status_word(%{enabled: false} = peer) do
    cond do
      not Ontic.Instances.connects?(peer) -> "Switched off"
      Line.open?(peer.name) -> "Connected"
      true -> "Not connected"
    end
  end

  def status_word(%{database_gone: %DateTime{}}), do: "Database down"
  def status_word(%{status: :online}), do: "Online"
  def status_word(%{status: :auth_error}), do: "Auth error"
  def status_word(%{status: :degraded}), do: "Degraded"
  def status_word(_peer), do: "Offline"

  attr :peer, :map, required: true
  attr :id, :string, required: true

  defp peer_lamp(assigns) do
    assigns = assign(assigns, word: status_word(assigns.peer), kind: lamp_kind(assigns.peer))

    ~H"""
    <.lamp kind={@kind} variant={:text} id={@id} class="shrink-0">{@word}</.lamp>
    """
  end

  defp lamp_kind(%{enabled: false} = peer),
    do: if(status_word(peer) == "Connected", do: "live", else: "quiet")

  defp lamp_kind(%{status: :online}), do: "live"
  defp lamp_kind(%{status: status}) when status in [:auth_error, :degraded], do: "stuck"
  defp lamp_kind(_peer), do: "quiet"

  attr :peer, :map, required: true
  attr :listed, :integer, default: nil, doc: "how many agents the list above it counts"
  attr :id, :string, required: true

  # What an online peer is doing now, from its snapshot; otherwise when
  # Ontic last reached it.
  defp peer_activity(%{peer: %{status: :online, snapshot: %{} = snapshot}} = assigns) do
    now = activity(snapshot)
    assigns = assign(assigns, %{now | working: assigns.listed || now.working})

    ~H"""
    <span
      :if={@waiting > 0 or @working > 0}
      id={@id}
      class="flex flex-wrap items-center gap-x-2 gap-y-1 text-meta text-graphite"
    >
      <span :if={@waiting > 0} class="flex items-center gap-1 text-turn-ink">
        {Ontic.Agents.Presence.word(:waiting)}
        <.badge>{@waiting}</.badge>
      </span>
      <span :if={@working > 0}>
        {@working} {plural(@working, "agent", "agents")} working
      </span>
    </span>
    """
  end

  defp peer_activity(assigns) do
    ~H"""
    <span id={@id} class="text-meta text-graphite">
      {if Ontic.Instances.connects?(@peer), do: "Connects to this machine", else: seen_line(@peer)}
    </span>
    """
  end

  @doc """
  The counts an online peer's snapshot gives: what waits on the owner there,
  agents working, workers running, and active flows.
  """
  @spec activity(map()) :: %{
          waiting: integer(),
          working: integer(),
          workers: integer(),
          flows: integer()
        }
  def activity(snapshot) do
    %{
      # A flagged ticket travels in the same list and asks nothing.
      waiting: Enum.count(snapshot["waiting"] || [], &(&1["kind"] != "bw")),
      working: Enum.count(snapshot["agents"] || [], &(&1["presence"] in ["working", "waiting"])),
      workers:
        Enum.count(
          snapshot["workers"] || [],
          &(&1["state"] in ["running", "waiting", "starting", "queued"])
        ),
      flows: length(List.wrap(snapshot["flows"]))
    }
  end

  @doc ~s(Compact per-host counts: "2 workers · 1 flow".)
  @spec host_counts(non_neg_integer(), non_neg_integer()) :: String.t()
  def host_counts(workers, flows) do
    "#{workers} #{plural(workers, "worker", "workers")} · #{flows} #{plural(flows, "flow", "flows")}"
  end

  defp peer_counts_line(%{snapshot: %{} = snapshot}) do
    %{workers: workers, flows: flows} = activity(snapshot)
    host_counts(workers, flows)
  end

  defp peer_counts_line(_peer), do: host_counts(0, 0)

  attr :peer, :map, required: true
  attr :local_build, :map, default: nil
  attr :id, :string, required: true

  # Build parity against this machine: Up to date (live-ink), Behind (<sha>) (turn-ink, never red)
  # or, when this machine is the one that is behind, Newer (<sha>).
  defp peer_parity_lamp(assigns) do
    parity = Remote.parity(assigns.peer, assigns.local_build)
    peer_build = Remote.peer_build(assigns.peer)

    assigns =
      assign(assigns,
        parity: parity,
        peer_sha: peer_build && peer_build.sha
      )

    ~H"""
    <.lamp :if={@parity == :current} kind="live" variant={:text} id={@id} class="shrink-0">
      Up to date
    </.lamp>
    <.lamp :if={@parity == :behind} kind="turn" variant={:text} id={@id} class="shrink-0">
      Behind (<span class="font-mono">{@peer_sha}</span>)
    </.lamp>
    <span :if={@parity == :newer} id={@id} class="shrink-0 text-caption text-graphite">
      Newer (<span class="font-mono">{@peer_sha}</span>)
    </span>
    <span
      :if={@parity == :unknown and @peer[:status] == :online}
      id={@id}
      data-parity="unknown"
      class="shrink-0 text-caption text-graphite"
    >
      Build unknown
    </span>
    """
  end

  @doc ~s(The busy line of an online peer: "2 agents working, 1 worker running".)
  @spec busy_line(non_neg_integer(), non_neg_integer()) :: String.t()
  def busy_line(0, 0), do: "Nothing running"

  def busy_line(working, workers) do
    [
      working > 0 && "#{working} #{plural(working, "agent", "agents")} working",
      workers > 0 && "#{workers} #{plural(workers, "worker", "workers")} running"
    ]
    |> Enum.filter(& &1)
    |> Enum.join(", ")
  end

  defp plural(1, one, _many), do: one
  defp plural(_n, _one, many), do: many

  attr :peer, :map, required: true
  attr :id, :string, required: true

  # The peer's follower, when an update there waits on the owner or is held.
  defp follower_lamp(assigns) do
    assigns = assign(assigns, :line, follower_line(assigns.peer))

    ~H"""
    <.lamp :if={@line} kind="turn" variant={:text} id={@id}>{@line}</.lamp>
    """
  end

  @doc """
  What a peer's follower says when it needs the owner, in words, never a
  sha; nil while it keeps up on its own.
  """
  @spec follower_line(map()) :: String.t() | nil
  def follower_line(%{snapshot: %{"updates" => %{}}}), do: nil

  def follower_line(%{status: :online, snapshot: %{"follower" => %{"state" => state}}})
      when is_binary(state) do
    cond do
      String.starts_with?(state, "needs #{Ontic.Compat.HostDefaults.owner()}") -> "Update ready"
      String.starts_with?(state, "blocked") -> "Updates on hold"
      String.starts_with?(state, "paused") -> "Updates paused"
      true -> nil
    end
  end

  def follower_line(_peer), do: nil

  @doc ~s(When Ontic last reached a peer: "Last seen at 06:41" or "Not reached yet".)
  @spec seen_line(map()) :: String.t()
  def seen_line(%{last_seen_at: nil}), do: "Not reached yet"
  def seen_line(%{last_seen_at: at}), do: "Last seen #{Ontic.Stamp.at(at)}"

  attr :peer, :map, required: true

  # Why a failing peer fails, under its row's state, with Retry and Diagnose.
  defp peer_problem(assigns) do
    ~H"""
    <.sheet
      id="peer-problem-sheet"
      desk={:popover}
      anchor={"#peer-instance-" <> @peer.name <> "-problem"}
      trigger={"#peer-instance-" <> @peer.name <> "-problem"}
      follow
      close="close-peer-problem"
      key={@peer.name}
      aria-label={"Why " <> @peer.name <> " is not reachable"}
    >
      <.failure
        id="peer-problem"
        failure={
          %{
            what: "Reaching #{@peer.name}",
            error: @peer[:error],
            at: @peer[:failed_at],
            host: @peer.name,
            modules: ["Ontic.Fleet.Peer", "Ontic.Fleet.Transport.SshTunnel"]
          }
        }
      >
        <:title>{status_word(@peer)}</:title>
        {problem_line(@peer)}
        <:retry>
          <.button
            id="peer-problem-retry"
            type="button"
            intent={:secondary}
            size="sm"
            phx-click="retry-peer"
            phx-value-name={@peer.name}
          >
            Retry
          </.button>
        </:retry>
      </.failure>
    </.sheet>
    """
  end

  @doc "The words a failing peer's popover shows: what happened and what comes next."
  @spec problem_line(map()) :: String.t()
  def problem_line(%{status: :auth_error} = peer),
    do: "#{peer[:error]} Check the tunnel key on both machines, then retry."

  def problem_line(%{database_gone: %DateTime{}} = peer),
    do: "#{Reach.why(peer)} Ontic runs there and cannot save. This goes away once it is back."

  def problem_line(%{status: :degraded} = peer),
    do: "#{peer[:error]} Ontic reads it again on the next change."

  def problem_line(peer),
    do: "#{Reach.why(peer) || peer[:error]} Ontic keeps trying on its own."

  attr :peer, :map, required: true
  attr :local_build, :map, default: nil
  attr :now, :any, required: true
  attr :checking, :any, required: true, doc: "the names of the machines that check themselves now"

  defp peer_sheet(assigns) do
    assigns =
      assign(assigns,
        peer_build: Remote.peer_build(assigns.peer),
        mcpd: Remote.mcpd(assigns.peer),
        mounts: names(assigns.peer, :mounts),
        skills: names(assigns.peer, :skills),
        check?: Remote.can?(assigns.peer, "machine_check"),
        checking?: assigns.peer.name in assigns.checking,
        transcripts: Transcripts.from_snapshot(assigns.peer[:snapshot]),
        kept: Kept.from_json(assigns.peer[:snapshot]["kept"]),
        target: if(unreachable_a_day?(assigns.peer, assigns.now), do: assigns.peer.ssh_target)
      )

    ~H"""
    <.sheet
      id="peer-sheet"
      close={JS.patch(tab_path("machines"))}
      desk={:drawer}
      key={@peer.name}
      pad={false}
      class="max-desk:max-h-sheet"
      role="dialog"
      aria-labelledby="peer-sheet-title"
    >
      <.sheet_head id="peer-sheet" icon="hero-computer-desktop" close={tab_path("machines")}>
        {@peer.name}
      </.sheet_head>
      <div
        id="peer-sheet-body"
        class="flex min-h-0 flex-1 flex-col gap-4 overflow-y-auto overscroll-contain px-4 pt-3.5 pb-safe-sheet desk:pb-4"
      >
        <div class="flex flex-wrap items-center gap-x-3 gap-y-1">
          <.peer_lamp peer={@peer} id="peer-sheet-lamp" />
          <.peer_parity_lamp peer={@peer} local_build={@local_build} id="peer-sheet-parity" />
          <span
            :if={@peer_build && @peer_build.sha}
            id="peer-sheet-build"
            class="text-meta text-graphite"
          >
            Build <span class="font-mono text-ink-2">{@peer_build.sha}</span>
          </span>
          <span id="peer-sheet-state" class="text-body-sm text-ink-2">{state_line(@peer)}</span>
        </div>
        <.follower_lamp peer={@peer} id="peer-sheet-follower" />
        <section :if={keyless?(@peer)} id="peer-sheet-keyless" class="grid grid-cols-1 gap-1.5">
          <h3>
            <.lamp kind="turn" variant={:text}>{keyless_line(@peer)}</.lamp>
          </h3>
          <p class="text-body-sm text-ink-2">
            This machine has no agent key for {@peer.name}. Ontic makes it from the shared key.
            Press Change this link and save a new shared key, then save the same key on {@peer.name}.
          </p>
        </section>
        <section
          :if={
            is_map(@peer[:snapshot]) and (@peer[:status] == :online or HostMeters.any?(@peer.name))
          }
          class="grid grid-cols-1 gap-1.5"
        >
          <h3 class="text-meta font-semibold text-graphite">
            {if @peer[:status] == :online, do: "Now", else: "Before it went"}
          </h3>
          <.live_component
            module={HostMeters}
            id={HostMeters.id("peer-sheet", @peer.name)}
            dom_id={OnticWeb.MachineStrip.dom_id("peer-sheet", :meters, @peer.name)}
            machine={@peer.name}
            away?={@peer[:status] != :online}
          >
            <:under :let={listed} :if={@peer[:status] == :online}>
              <.peer_activity peer={@peer} listed={listed} id="peer-sheet-activity" />
            </:under>
          </.live_component>
          <div
            :if={@peer[:status] == :online}
            class="flex flex-wrap items-center justify-between gap-2"
          >
            <span id="peer-sheet-counts" class="text-meta text-graphite tabular-nums">
              {peer_counts_line(@peer)}
            </span>
            <.button
              id="peer-sheet-workers"
              intent={:secondary}
              size="sm"
              navigate={"/workers?instance=" <> URI.encode(@peer.name)}
            >
              View workers
            </.button>
          </div>
          <p
            :if={
              @peer[:status] == :online and outbox_summary_line(@peer[:snapshot]["outbox_summary"])
            }
            id="peer-sheet-outbox"
            class="text-meta text-graphite"
          >
            {outbox_summary_line(@peer[:snapshot]["outbox_summary"])}
          </p>
        </section>
        <section :if={@kept} class="grid grid-cols-1 gap-1.5">
          <h3 class="text-meta font-semibold text-graphite">Kept on its disk</h3>
          <OnticWeb.KeptComponents.kept id="peer-sheet-kept" kept={@kept} />
        </section>
        <section
          :if={@mcpd || @check? || @mounts != []}
          id="peer-sheet-mcp"
          class="grid grid-cols-1 gap-1.5"
        >
          <h3 class="text-meta font-semibold text-graphite">MCP servers</h3>
          <div :if={@mcpd} class="flex flex-wrap items-center gap-x-3 gap-y-1">
            <span class="text-body-sm text-ink">mcpd</span>
            <.lamp id="peer-sheet-mcpd" kind={mcpd_kind(@mcpd.state)} variant={:text}>
              {mcpd_words(@mcpd.state)}
            </.lamp>
            <span :if={@mcpd.checked_at} class="text-meta text-graphite">
              Last answered {Stamp.at(@mcpd.checked_at, @now)}
            </span>
          </div>
          <p :if={@mounts != []} id="peer-sheet-mounts" class="text-body-sm text-ink-2 wrap-anywhere">
            {Enum.join(@mounts, ", ")}
          </p>
          <.button
            :if={@check?}
            id="peer-sheet-check"
            intent={:secondary}
            size="sm"
            phx-click="check-peer"
            phx-value-name={@peer.name}
            disabled={@checking? or Remote.down?(@peer)}
            class="justify-self-start"
          >
            {if @checking?, do: "Checking", else: "Check now"}
          </.button>
        </section>
        <section :if={@skills != []} class="grid grid-cols-1 gap-1.5">
          <h3 class="text-meta font-semibold text-graphite">Shared skills</h3>
          <p id="peer-sheet-skills" class="text-body-sm text-ink-2 wrap-anywhere">
            {Enum.join(@skills, ", ")}
          </p>
        </section>
        <section :if={@transcripts != []} class="grid grid-cols-1 gap-1.5">
          <h3 class="text-meta font-semibold text-graphite">Transcripts</h3>
          <.transcripts findings={@transcripts} id="peer-sheet-transcripts" />
        </section>
        <section class="grid grid-cols-1 gap-1.5">
          <h3 class="text-meta font-semibold text-graphite">Shared domains</h3>
          <div class="flex flex-wrap items-center gap-2">
            <.domain_tag :for={domain <- @peer.allowed_domains} domain={domain} />
          </div>
        </section>
        <section :if={one_way?(@peer)} id="peer-sheet-one-way" class="grid grid-cols-1 gap-1.5">
          <h3 class="text-meta font-semibold text-graphite">Calls go one way</h3>
          <p class="text-body-sm text-ink-2">
            This machine calls {@peer.name} and shows what runs there. {@peer.name} can't call this
            machine, and this machine takes no messages, facts or sessions from it.
          </p>
        </section>
        <section
          :if={!one_way?(@peer) and agents_may(@peer)}
          id="peer-sheet-agents"
          class="grid grid-cols-1 gap-1.5"
        >
          <h3 class="text-meta font-semibold text-graphite">Its agents here</h3>
          <p class="text-body-sm text-ink-2">{agents_may(@peer)}</p>
        </section>
        <section :if={@target} id="peer-sheet-target" class="grid grid-cols-1 gap-1.5">
          <h3 class="text-meta font-semibold text-graphite">SSH address</h3>
          <p class="text-body-sm text-ink-2">
            Not reached for over a day. Check that this address is still right.
          </p>
          <code class="font-mono text-body-sm break-all text-ink">{@target}</code>
        </section>
        <.button
          :if={Remote.can?(@peer, "settings")}
          id="peer-sheet-settings"
          intent={:secondary}
          size="sm"
          navigate={OnticWeb.LinkedSettingsLive.path(@peer.name)}
          class="justify-self-start self-start"
        >
          Settings of {@peer.name}
        </.button>
        <.button
          id="peer-sheet-link"
          intent={:secondary}
          size="sm"
          phx-click="link-machine"
          phx-value-name={@peer.name}
          class="justify-self-start self-start"
        >
          Change this link
        </.button>
      </div>
    </.sheet>
    """
  end

  defp names(peer, kind) do
    case Remote.catalog(peer, kind) do
      {:reporting, names} -> names
      _unknown -> []
    end
  end

  defp mcpd_kind(:connected), do: "live"
  defp mcpd_kind(:unreachable), do: "stuck"
  defp mcpd_kind(_off_or_checking), do: "quiet"

  defp mcpd_words(:connected), do: "Connected"
  defp mcpd_words(:off), do: "Switched off"
  defp mcpd_words(:checking), do: "Checking"
  defp mcpd_words(:unreachable), do: "Not answering"

  defp keyless?(peer), do: peer[:keyless] not in [nil, []]

  # A machine that only connects to this one takes what agents here send without the key.
  defp keyless_line(%{keyless: missing} = peer) do
    who =
      case peer.allowed_domains -- missing do
        [] ->
          "Agents"

        _others ->
          missing
          |> Enum.map_join(" and ", &to_string/1)
          |> String.capitalize()
          |> Kernel.<>(" agents")
      end

    if Ontic.Instances.connects?(peer),
      do: "#{who} there can't use this link yet",
      else: "#{who} can't use this link yet"
  end

  # peers.json says this machine calls the peer and the peer never calls back.
  defp one_way?(peer),
    do: peer[:may_call_here] == false and not Enum.any?(acts(peer), &elem(&1, 1))

  defp acts(peer),
    do: [
      {"write to agents", peer[:may_write_here] != false},
      {"read threads and memory", peer[:may_ask_here] != false},
      {"start work", peer[:may_start_here] != false}
    ]

  # What the peer's agents may do here, once it is not the same for all of the link.
  defp agents_may(peer) do
    {on, off} = Enum.split_with(acts(peer), &elem(&1, 1))
    in? = peer[:may_call_here] != false

    if in? and off == [] do
      nil
    else
      [
        on != [] && "They may #{listed(on, "and")}.",
        off != [] && "They may not #{listed(off, "or")}.",
        in? || "#{peer.name} can't show what runs on this machine."
      ]
      |> Enum.filter(&is_binary/1)
      |> Enum.join(" ")
    end
  end

  defp listed(acts, word) do
    case Enum.map(acts, &elem(&1, 0)) do
      [one] -> one
      many -> Enum.join(Enum.drop(many, -1), ", ") <> " #{word} " <> List.last(many)
    end
  end

  @doc """
  Whether a switched-on peer has been out of reach for 24 hours or more by
  `now`, counted from when Ontic last reached it, or from its first
  failure when it never did.
  """
  @spec unreachable_a_day?(map(), DateTime.t()) :: boolean()
  def unreachable_a_day?(%{enabled: false}, _now), do: false
  def unreachable_a_day?(%{status: :online}, _now), do: false

  def unreachable_a_day?(peer, now) do
    case peer[:last_seen_at] || peer[:failed_at] do
      nil -> false
      since -> DateTime.diff(now, since) >= 86_400
    end
  end

  defp state_line(%{enabled: false} = peer) do
    case status_word(peer) do
      "Switched off" -> "Ontic leaves it alone while it is switched off."
      "Connected" -> "It opened the connection to this machine and fetches its messages."
      _not_now -> "It opens the connection to this machine itself. Messages wait until then."
    end
  end

  defp state_line(%{status: status} = peer) when status in [:auth_error, :degraded],
    do: problem_line(peer)

  defp state_line(peer) do
    if why = Reach.why(peer), do: "#{seen_line(peer)}. #{why}", else: seen_line(peer)
  end

  defp outbox_summary_line(%{} = summary) do
    parts =
      [
        (q = summary["queued"] || 0) > 0 && "#{q} queued",
        (f = summary["failed"] || 0) > 0 && "#{f} failed",
        (e = summary["expired"] || 0) > 0 && "#{e} expired"
      ]
      |> Enum.filter(&is_binary/1)

    if parts != [], do: "Outbox: " <> Enum.join(parts, ", "), else: nil
  end

  defp outbox_summary_line(_), do: nil

  attr :id, :string, required: true
  attr :label, :string, default: nil
  slot :head
  slot :inner_block, required: true

  defp fact_row(assigns) do
    ~H"""
    <div id={@id} class="flex flex-col gap-1 py-3 desk:flex-row desk:gap-4 desk:px-4">
      <dt class="flex shrink-0 items-center text-meta text-graphite desk:w-28">
        {if(@head != [], do: render_slot(@head), else: @label)}
      </dt>
      <dd class="min-w-0 flex-1 text-body-sm text-ink">{render_slot(@inner_block)}</dd>
    </div>
    """
  end

  attr :findings, :list, required: true
  attr :id, :string, required: true

  @doc "The programs of a machine that delete their own transcripts (ontic.platform.transcripts_kept)."
  def transcripts(assigns) do
    ~H"""
    <ul id={@id <> "-list"} class="grid grid-cols-1 gap-2">
      <li :for={finding <- @findings} class="grid min-w-0 grid-cols-1 gap-0.5 text-body-sm">
        <span class="wrap-anywhere text-ink">
          {if(finding.program == :claude, do: "Claude Code", else: "Gemini CLI")}
          <span class="font-mono text-ink-2">{finding.place || "in another folder"}</span>
        </span>
        <span class="text-ink-2">{transcripts_state(finding)}</span>
        <span class="text-meta wrap-anywhere text-graphite">
          Set <span class="font-mono">{elem(transcripts_setting(finding), 0)}</span>
          to <span class="font-mono">{elem(transcripts_setting(finding), 1)}</span>
          in its settings file.
        </span>
      </li>
    </ul>
    """
  end

  defp transcripts_state(%{program: :gemini, state: :missing}),
    do: "Has no settings file, so it may delete transcripts after 30 days."

  defp transcripts_state(%{program: :gemini, state: :unset, days: days}),
    do: "Sets no choice, so it may delete transcripts after #{days || 30} days."

  defp transcripts_state(%{program: :gemini, state: :unreadable}),
    do: "Its settings file can't be read here, so look yourself."

  defp transcripts_state(%{state: :missing}),
    do: "Has no settings file, so it deletes transcripts after 30 days."

  defp transcripts_state(%{state: :unset}),
    do: "Sets no time, so it deletes transcripts after 30 days."

  defp transcripts_state(%{state: :unreadable}),
    do: "Its settings file can't be read, so it may delete transcripts after 30 days."

  defp transcripts_state(%{days: nil}), do: "Deletes old transcripts."

  defp transcripts_state(%{days: days}),
    do: "Deletes transcripts after #{days} #{plural(days, "day", "days")}."

  defp transcripts_setting(%{program: :claude}), do: {"cleanupPeriodDays", "99999"}
  defp transcripts_setting(_gemini), do: {"general.sessionRetention.enabled", "false"}

  attr :harness, :atom, required: true
  attr :turns, :integer, required: true

  # Answers that named no fact (ontic.attention.uncited_lead_line). Nothing waits on the
  # owner here, so it stands with the program and not on Home.
  defp uncited(assigns) do
    ~H"""
    <div id={"uncited-#{@harness}"} class="grid basis-full gap-2 text-meta text-graphite">
      <p class="max-w-(--o-layout-object)">
        In {if(@turns == 1, do: "1 turn", else: "#{@turns} turns")} of the last {Ontic.Tools.Status.uncited_days()} days it did not say which of Ontic's facts its answer used. You can leave this: a turn drops out of the count after {Ontic.Tools.Status.uncited_days()} days. Re-run acceptance asks your saved test questions again and opens the results. The old replies stay as they are.
      </p>
      <div>
        <.button
          id={"rerun-#{@harness}"}
          type="button"
          size="sm"
          phx-click="rerun_acceptance"
          phx-value-harness={@harness}
        >
          Re-run acceptance
        </.button>
      </div>
    </div>
    """
  end

  attr :harness, :atom, required: true
  attr :result, :map, default: nil

  defp canary(%{result: nil} = assigns) do
    ~H"""
    <.lamp kind="quiet" variant={:text} id={"canary-#{@harness}-lamp"}>Not checked yet</.lamp>
    """
  end

  defp canary(%{result: %{status: :match}} = assigns) do
    ~H"""
    <span class="flex flex-wrap items-center gap-x-2 gap-y-1">
      <.lamp kind="live" variant={:text} id={"canary-#{@harness}-lamp"}>Works</.lamp>
      <span class="text-meta text-graphite">
        {version_line(@result)}
      </span>
    </span>
    """
  end

  defp canary(%{result: %{status: _drift_or_no_answer}} = assigns) do
    ~H"""
    <.failure
      id={"canary-#{@harness}-drift"}
      failure={
        %{
          what: "The #{harness_text(@harness)} protocol check",
          error: Enum.join(@result.differences, "; "),
          at: @result.at,
          modules: ["Ontic.Canary"]
        }
      }
    >
      {canary_words(@result, @harness)}
    </.failure>
    """
  end

  # What changed stays in the failure Diagnose carries. No version means
  # the check never got a working reply.
  defp canary_words(%{status: :no_answer, version: nil, differences: [why | _]}, harness),
    do: "#{harness_text(harness)} did not start: #{why}."

  defp canary_words(%{version: nil}, harness),
    do: "Could not check #{harness_text(harness)} on this machine."

  defp canary_words(_result, harness), do: "Could not read #{harness_text(harness)}'s reply."

  defp version_line(%{version: nil, at: at}), do: "Checked #{Ontic.Stamp.at(at)}"
  defp version_line(%{version: v, at: at}), do: "Version #{v}, checked #{Ontic.Stamp.at(at)}"

  @doc """
  When the catalog last answered, or that it is checking now, and a stalled
  read as a failure naming its file.
  """
  attr :host, :map, required: true

  def checked(assigns) do
    ~H"""
    <p id="host-checked" class="flex items-center gap-2 text-meta text-graphite">
      <%= cond do %>
        <% @host.scanning? or @host.checked_at == nil -> %>
          <.spinner size="sm" /> Checking {Paths.this_machine()}.
        <% true -> %>
          Checked {Ontic.Stamp.at(@host.checked_at)}.
      <% end %>
    </p>
    <.failure
      :if={@host.stalled}
      id="host-stalled"
      failure={
        %{
          what: "Checking " <> Paths.this_machine(),
          error: "no answer within 2 s reading #{@host.stalled}",
          modules: ["Ontic.HostCatalog"]
        }
      }
    >
      Reading <code class="font-mono">{@host.stalled}</code>
      got no answer within 2 s, so this shows the last check. macOS's folder guard or iCloud may be holding it.
    </.failure>
    """
  end

  defp profiles_label(count, harness_profiles) do
    names = Enum.map_join(harness_profiles, " and ", fn {harness, _} -> harness_text(harness) end)
    "#{count} #{plural(count, "profile", "profiles")} on #{names}. Open Profiles."
  end

  ## Profiles

  @doc """
  The Profiles tab (ontic.web.shell.req.instances_profiles): Ontic's own
  model and image generation first, then one card per harness this host
  runs with a row per profile the host has. Each row reads its domain and,
  from `limits` (`Ontic.Usage.windows/1`), its sign-in state and weekly
  headroom, and opens a menu (`ctx`) with Use for work or Use for
  personal. The profiles only the domain table maps close the card on one
  Not on this machine line. Either use applies at once. Add a profile opens
  `adding`'s sheet with the profile manager commands that make one.
  """
  attr :host, :map, required: true
  attr :domains, :map, required: true
  attr :programs, :list, required: true, doc: "Ontic.Instances.Harnesses.states/0"
  attr :domains_here, :list, default: [:work], doc: "the domains this machine serves"
  attr :ctx, :map, default: nil, doc: "the open row menu (`profile_ctx/2`), nil at rest"
  attr :editing_note, :any, default: nil
  attr :limits, :any, default: nil, doc: "an AsyncResult of Usage.windows/1, or nil"
  attr :profile_pins, :map, default: %{}
  attr :peers, :list, default: []
  attr :work_only, :boolean, default: false
  attr :adding, :map, default: nil, doc: "Add a profile's %{harness, name} while open"
  attr :add_harnesses, :list, default: []
  attr :house, :map, default: nil, doc: "Ontic's model, as OnticWeb.InstancesLive reads it"
  attr :house_edit, :map, default: nil, doc: "the pick being changed while its sheet is open"
  attr :image_gen, :map, default: nil, doc: "image generation, as OnticWeb.InstancesLive reads it"

  attr :image_gen_edit, :any,
    default: nil,
    doc: "the choice being browsed while its sheet is open"

  def profiles(assigns) do
    cards =
      for %{harness: harness} = program <- assigns.programs,
          do:
            harness
            |> profile_card(assigns.host, assigns.domains)
            |> Map.merge(program)
            |> unknown(assigns.host)

    one_domain = Enum.filter(assigns.peers, &one_domain?/1)

    # A link with one domain needs a mark on every login. A program that was found needs one
    # before anything starts on it by itself, when this machine has both domains.
    asks? = fn card ->
      card.on? and (one_domain != [] or (card.found? and length(assigns.domains_here) > 1))
    end

    unmarked =
      for card <- cards, asks?.(card), %{here?: true, domain: nil} = row <- card.rows do
        Map.put(row, :found?, card.found?)
      end

    assigns =
      assign(assigns,
        cards: cards,
        unmarked: unmarked,
        one_domain: one_domain,
        limits_error: limits_error(assigns.limits),
        windows: limits_by_profile(assigns.limits)
      )

    ~H"""
    <div
      id="profiles-tab"
      class="relative grid grid-cols-1 gap-4"
      phx-hook="LeaveGuard"
      data-leave="Leave and lose your note changes?"
    >
      <div id="profiles-actions" class="flex flex-wrap items-center gap-x-3 gap-y-2 px-1">
        <div class="grid min-h-lh min-w-0 flex-1 items-center text-meta text-graphite">
          <p
            :if={@work_only}
            id="profiles-work-only"
            class={["col-start-1 row-start-1", @limits && @limits.loading && "invisible"]}
          >
            This machine serves work only.
          </p>
          <p
            :if={@limits && @limits.loading}
            id="profiles-limits-loading"
            role="status"
            class="col-start-1 row-start-1 flex items-center gap-2"
          >
            <.spinner size="sm" /> Loading limits
          </p>
        </div>
        <.button
          :if={@add_harnesses != []}
          id="add-profile"
          type="button"
          intent={:secondary}
          size="sm"
          phx-click="add-profile"
          aria-haspopup="dialog"
          aria-expanded={to_string(@adding != nil)}
        >
          <.icon name="hero-plus-mini" class="size-4" /> Add a profile
        </.button>
      </div>
      <.checked :if={@host.checked_at == nil or @host.stalled} host={@host} />
      <.unmarked_logins
        :if={@unmarked != []}
        rows={@unmarked}
        peers={@one_domain}
      />
      <.house_card :if={@house} domains={@domains} house={@house} editing={@house_edit} />
      <.image_gen_card
        :if={@image_gen}
        domains={@domains}
        image_gen={@image_gen}
        editing={@image_gen_edit}
      />
      <.failure
        :if={@limits_error}
        id="profiles-limits-failure"
        failure={
          %{
            what: "Reading profile limits",
            error: inspect(@limits_error),
            modules: ["Ontic.Logins", "Ontic.Usage"]
          }
        }
      >
        Could not read profile limits.
        <:retry>
          <.button id="profiles-limits-retry" size="sm" phx-click="retry-limits">
            Retry limits
          </.button>
        </:retry>
      </.failure>
      <article
        :for={card <- @cards}
        id={"profiles-" <> Atom.to_string(card.harness)}
        class={section_class()}
      >
        <header class="flex flex-wrap items-center gap-x-3 gap-y-2 desk:px-4 py-3">
          <h2 class="min-w-0 wrap-anywhere">
            <.harness_name harness={card.harness} class="text-body" mark="size-4" />
          </h2>
          <.program_switch program={card} />
        </header>
        <.program_note
          :if={card.pick == :off or card.installed? == false}
          program={card}
          host={@host}
        />
        <p
          :if={card.unknown?}
          id={"program-#{card.harness}-unknown"}
          class="border-t border-line desk:px-4 py-3 text-body-sm text-ink-2"
        >
          Ontic cannot check this login. It starts only when you pick it. Tap On to let Ontic pick it too.
        </p>
        <p
          :if={card.on? and card.rows == [] and @host.checked_at != nil}
          id={"profiles-" <> Atom.to_string(card.harness) <> "-empty"}
          class="border-t border-line desk:px-4 py-3 text-body-sm text-graphite"
        >
          No profiles on this machine yet.
        </p>
        <.row_menus
          :if={card.on? and card.rows != []}
          id={"profiles-#{card.harness}-menus"}
          rows="[data-profile-row]"
        >
          <ul class="divide-y divide-line border-t border-line">
            <.profile_row
              :for={row <- card.rows}
              :if={here?(row, @host)}
              row={row}
              editing={@editing_note == {row.harness, row.name}}
              work_only={@work_only}
              pins={profile_pins(row, @profile_pins, @house, @image_gen)}
              window={@windows[{card.harness, row.name}]}
            />
            <.missing_profiles
              :if={Enum.any?(card.rows, &(!here?(&1, @host)))}
              harness={card.harness}
              rows={Enum.reject(card.rows, &here?(&1, @host))}
            />
          </ul>
        </.row_menus>
      </article>
      <.profile_menu :if={@ctx} ctx={@ctx} />
      <.add_profile :if={@adding} adding={@adding} harnesses={@add_harnesses} host={@host} />
    </div>
    """
  end

  # Whether nothing says that a found program has a working login, so no automatic pick
  # takes it (`Ontic.Domains.automatic?/2`). The owner's tap on On lifts that.
  defp unknown(card, host) do
    asked? = fn row ->
      Ontic.HostCatalog.account(host, card.harness, row.name) != nil or
        Ontic.HostCatalog.signed_in?(host, card.harness, row.name)
    end

    here = for row <- card.rows, row.here? and not row.disabled, do: row
    unknown? = card.on? and card.found? and here != [] and not Enum.any?(here, asked?)
    Map.put(card, :unknown?, unknown?)
  end

  attr :program, :map, required: true
  attr :host, :map, required: true

  # Why a program is not used here, and the way to use it.
  defp program_note(%{program: %{pick: :off}} = assigns) do
    ~H"""
    <p
      id={"program-#{@program.harness}-off-note"}
      class="border-t border-line desk:px-4 py-3 text-body-sm text-ink-2"
    >
      Nothing new starts on it.
      <span :if={@program.installed? == false}>It is not installed on this machine.</span>
      <span :if={@program.installed? != false}>What runs now goes on.</span>
    </p>
    """
  end

  defp program_note(assigns) do
    ~H"""
    <div
      id={"program-#{@program.harness}-missing"}
      class="grid grid-cols-1 gap-3 border-t border-line desk:px-4 py-3"
    >
      <p class="text-body-sm text-ink-2">
        Not installed on {Paths.this_machine()}. Ontic uses it once it is installed and signed in.
      </p>
      <.commands
        id={"program-#{@program.harness}-install"}
        commands={install_commands(@program.harness)}
      />
      <.button
        id={"program-#{@program.harness}-check"}
        type="button"
        intent={:secondary}
        size="sm"
        phx-click="check-profiles"
        disabled={@host.scanning?}
        class="justify-self-start"
      >
        <.icon name="hero-arrow-path-mini" class="size-4" /> Check now
      </.button>
    </div>
    """
  end

  @doc "The commands that install `harness` and sign it in, as its maker gives them."
  @spec install_commands(atom()) :: [{String.t(), String.t()}]
  def install_commands(harness) do
    {install, sign_in} =
      case harness do
        :claude -> {"curl -fsSL https://claude.ai/install.sh | bash", "claude"}
        :codex -> {"npm install -g @openai/codex", "codex login"}
        :antigravity -> {"curl -fsSL https://antigravity.google/cli/install.sh | bash", "agy"}
        :grok -> {"curl -fsSL https://x.ai/cli/install.sh | bash", "grok"}
      end

    [{install, "Install it in a terminal on " <> Paths.this_machine()}, {sign_in, "Sign in once"}]
  end

  # A link that is on, serves one domain and lets that machine read here.
  defp one_domain?(peer) do
    (peer.enabled or Ontic.Instances.connects?(peer)) and
      match?([_one], peer.allowed_domains) and peer[:may_call_here] != false
  end

  attr :rows, :list, required: true
  attr :peers, :list, required: true

  # The logins nobody marked, while a linked machine gets one domain only or the program was
  # just found. The rows below show them as Work, so here neither choice is lit.
  defp unmarked_logins(assigns) do
    found = for %{found?: true, harness: harness} <- assigns.rows, uniq: true, do: harness
    assigns = assign(assigns, :found, Enum.map(found, &{harness_text(&1), true}))

    ~H"""
    <section
      id="unmarked-logins"
      aria-labelledby="unmarked-logins-title"
      class={section_class()}
    >
      <header class="grid gap-0.5 desk:px-4 py-3">
        <h2 id="unmarked-logins-title" class="text-body font-semibold text-ink">
          {length(@rows)} {plural(length(@rows), "login has", "logins have")} no mark
        </h2>
        <p id="unmarked-logins-why" class="text-body-sm text-ink-2">
          Without a mark a login counts as work. {link_reach(@peers, :work)} {link_reach(
            @peers,
            :personal
          )}
          <span :if={@found != []} id="unmarked-logins-found">
            {listed(@found, "and")} {if length(@found) == 1, do: "is", else: "are"} new here. Until you mark the login, nothing starts on it by itself.
          </span>
        </p>
      </header>
      <ul class="divide-y divide-line border-t border-line">
        <li
          :for={row <- @rows}
          id={"unmarked-" <> profile_key(row.harness, row.name)}
          class="flex flex-wrap items-center gap-x-3 gap-y-2 desk:px-4 py-2.5"
        >
          <span class="flex min-w-0 grow basis-56 items-center gap-2 text-body-sm font-semibold text-ink">
            <.harness_mark harness={row.harness} class="size-4 shrink-0" />
            <span class="min-w-0 wrap-anywhere">
              {(row.account && row.account.name) || row.name}
            </span>
          </span>
          <.segmented
            id={"unmarked-" <> profile_key(row.harness, row.name) <> "-domain"}
            label={"Mark " <> row.name}
            name="domain"
            on_pick="map-profile"
            phx-value-harness={row.harness}
            phx-value-profile={row.name}
            options={[%{value: :personal, label: "Personal"}, %{value: :work, label: "Work"}]}
            size="sm"
          />
        </li>
      </ul>
    </section>
    """
  end

  defp link_reach(peers, domain) do
    case for(%{allowed_domains: [^domain], name: name} <- peers, do: name) do
      [] ->
        nil

      names ->
        # A frame names no third machine.
        who =
          if Paths.framed?(),
            do: plural(length(names), "A linked machine", "Linked machines"),
            else: listed(Enum.map(names, &{&1, true}), "and")

        "#{who} #{plural(length(names), "gets", "get")} " <>
          if(domain == :work,
            do: "work only, so such a login shows there.",
            else: "personal only, so such a login does not show there."
          )
    end
  end

  attr :house, :map, required: true
  attr :domains, :map, required: true
  attr :editing, :map, default: nil

  @doc """
  Ontic's model, the first card on Profiles (ontic.house.req.settings_card):
  the pick on one line, the harness's mark, the model, the profile's tag
  and Default until the owner saves one; what it does with today's count and
  the last run's time; the note when a work pick at home leaves personal
  threads alone; and the last run's failure with Diagnose. Change opens
  the picker.
  """
  def house_card(assigns) do
    pick = assigns.house.pick

    assigns =
      assign(assigns,
        pick: pick,
        domain:
          pick.profile &&
            (Domains.mapped_domain(assigns.domains, {pick.harness, pick.profile}) || :work),
        model: Ontic.Harness.Models.label(pick.harness, pick.profile, pick.model),
        failed: failed_run(assigns.house.last_run)
      )

    ~H"""
    <article id="house-card" class={section_class()}>
      <header class="flex flex-wrap items-center gap-x-3 gap-y-2 desk:px-4 py-3">
        <h2 class="min-w-0 flex-1 text-body font-semibold text-ink">Ontic's model</h2>
        <.button
          id="house-change"
          type="button"
          intent={:secondary}
          size="sm"
          phx-click="house-change"
          aria-haspopup="dialog"
          aria-expanded={to_string(@editing != nil)}
        >
          Change
        </.button>
      </header>
      <div class="grid grid-cols-1 gap-2 border-t border-line py-3 desk:px-4">
        <p id="house-pick" class="flex min-w-0 flex-wrap items-center gap-x-2 gap-y-1 text-body-sm">
          <.harness_mark harness={@pick.harness} class="size-4" />
          <span class="min-w-0 font-semibold wrap-anywhere text-ink">{@model}</span>
          <.profile_tag
            :if={@pick.profile}
            profile={@pick.profile}
            account={Ontic.Logins.name({@pick.harness, @pick.profile})}
            domain={@domain}
          />
          <span :if={!@pick.profile} class="text-graphite">No profile on this machine yet</span>
          <.lamp :if={!@pick.saved?} id="house-default" kind="quiet" variant={:text}>Default</.lamp>
        </p>
        <p id="house-caption" class="text-meta text-pretty text-graphite">
          {house_caption(@house)}
        </p>
        <p
          :if={@house.note}
          id="house-note"
          class="flex items-start gap-1.5 text-meta text-pretty text-ink-2"
        >
          <.icon name="hero-shield-check-mini" class="mt-0.5 size-4 shrink-0 text-icon" />
          <span class="min-w-0">{@house.note}</span>
        </p>
        <.failure
          :if={@failed}
          id="house-failure"
          failure={@failed}
        >
          Last run failed. {sentence(@failed.error)}
        </.failure>
      </div>
      <.house_sheet :if={@editing} house={@house} editing={@editing} />
    </article>
    """
  end

  defp house_caption(%{runs_today: 0, last_run: nil}),
    do: "Names new threads and describes projects. No runs yet."

  defp house_caption(%{runs_today: n, last_run: last}) do
    today = if n == 0, do: "None today", else: "#{n} today"

    "Names new threads and describes projects. #{today}, last #{Ontic.Stamp.at(last.inserted_at)}."
  end

  defp failed_run(%{error: error} = run) when is_binary(error) do
    %{
      what: "Ontic's model",
      error: error,
      at: run.inserted_at,
      records: Enum.reject([run.id, run.subject_id], &is_nil/1),
      modules: ["Ontic.House", "Ontic.House.Runner", "Ontic.Jobs.House"]
    }
  end

  defp failed_run(_run), do: nil

  # A runner's words as a sentence: a capital first, a period last.
  defp sentence(text) do
    {first, rest} = String.split_at(String.trim(text), 1)
    text = String.upcase(first) <> rest
    if String.ends_with?(text, [".", "!", "?"]), do: text, else: text <> "."
  end

  attr :house, :map, required: true
  attr :editing, :map, required: true

  # The picker: Runs on, each profile as its harness's mark and name and
  # its tag, Claude's then Codex's, a refused one greyed with its reason;
  # then Model from that profile's catalog; then Save. Both are lists in
  # the sheet, never menus over it, so nothing runs past the sheet's box.
  defp house_sheet(assigns) do
    editing = assigns.editing

    assigns =
      assign(assigns,
        choices: Enum.sort_by(assigns.house.choices, & &1.harness),
        models: Ontic.Harness.Models.entries(editing.harness, editing.profile)
      )

    ~H"""
    <.sheet
      id="house-sheet"
      width={:panel}
      desk={:popover}
      anchor="#house-change"
      trigger="#house-change"
      follow
      close="house-close"
      pad={false}
      class="max-desk:max-h-11/12"
      role="dialog"
      aria-labelledby="house-sheet-title"
    >
      <h2
        id="house-sheet-title"
        class="shrink-0 px-4 pt-1 pb-3 text-body font-semibold text-ink desk:px-3.5 desk:pt-3.5"
      >
        Ontic's model
      </h2>
      <div
        id="house-sheet-body"
        class="grid min-h-0 flex-1 content-start gap-4 overflow-y-auto overscroll-contain px-4 desk:max-h-house-picker desk:px-3.5"
      >
        <.radio_list id="house-runs-on" legend="Runs on">
          <.radio_card
            :for={choice <- @choices}
            id={"house-runs-on-#{choice.harness}-#{choice.profile}"}
            name="house-runs-on"
            value={"#{choice.harness}:#{choice.profile}"}
            checked={
              choice.harness == @editing.harness and
                Ontic.Runtime.Profiles.same_login?(choice.harness, choice.profile, @editing.profile)
            }
            in_list
            phx-click={
              JS.push("house-profile", value: %{harness: choice.harness, profile: choice.profile})
            }
          >
            <OnticWeb.ThreadComponents.pair
              harness={choice.harness}
              profile={choice.profile}
              account={choice.account}
              domain={choice.domain}
            />
          </.radio_card>
        </.radio_list>
        <.radio_list :if={@models != []} id="house-model" legend="Model">
          <.radio_card
            :for={entry <- @models}
            id={"house-model-" <> entry.id}
            name="house-model"
            value={entry.id}
            label={entry.label}
            checked={entry.id == @editing.model}
            in_list
            phx-click={JS.push("house-model", value: %{model: entry.id})}
          />
        </.radio_list>
      </div>
      <div class="mt-3 flex shrink-0 flex-wrap items-center justify-end gap-2 border-t border-line px-4 pt-3 pb-safe-sheet desk:p-3.5">
        <.button id="house-cancel" type="button" intent={:tertiary} phx-click="house-close">
          Cancel
        </.button>
        <.button
          id="house-save"
          type="button"
          intent={:primary}
          phx-click="house-save"
          disabled={@editing.profile == nil}
          phx-disable-with="Saving"
        >
          Save model
        </.button>
      </div>
    </.sheet>
    """
  end

  attr :image_gen, :map, required: true
  attr :domains, :map, required: true
  attr :editing, :any, default: nil

  @doc """
  Image generation, the card after Ontic's model on Profiles
  (ontic.tools.image_gen_setting): where agents make images, Auto with the
  profile it runs on now, one profile the owner picked, or Off. Auto reads as
  the harness's mark and name, the profile's tag and an Auto lamp, the
  profile a thread of the host's own domain would use. Change opens the
  picker.
  """
  def image_gen_card(assigns) do
    %{setting: setting, resolved: resolved} = assigns.image_gen
    shown = if setting.mode == :custom, do: setting, else: resolved

    assigns =
      assign(assigns,
        setting: setting,
        shown: shown,
        domain:
          shown &&
            (Domains.mapped_domain(assigns.domains, {shown.harness, shown.profile}) || :work)
      )

    ~H"""
    <article id="image-gen-card" class={section_class()}>
      <header class="flex flex-wrap items-center gap-x-3 gap-y-2 desk:px-4 py-3">
        <h2 class="min-w-0 flex-1 text-body font-semibold text-ink">Image generation</h2>
        <.button
          id="image-gen-change"
          type="button"
          intent={:secondary}
          size="sm"
          phx-click="image-gen-change"
          aria-haspopup="dialog"
          aria-expanded={to_string(@editing != nil)}
        >
          Change
        </.button>
      </header>
      <div class="grid grid-cols-1 gap-2 border-t border-line py-3 desk:px-4">
        <p
          id="image-gen-pick"
          class="flex min-w-0 flex-wrap items-center gap-x-2 gap-y-1 text-body-sm"
        >
          <%= cond do %>
            <% @setting.mode == :off -> %>
              <.icon name="hero-no-symbol-mini" class="size-4 text-icon" />
              <span class="font-semibold text-ink">Off</span>
            <% @shown == nil -> %>
              <span class="font-semibold text-ink">Auto</span>
              <span class="text-graphite">No profile on this machine can make images yet</span>
            <% true -> %>
              <.harness_name harness={@shown.harness} mark="size-4" />
              <.profile_tag
                profile={@shown.profile}
                account={Ontic.Logins.name({@shown.harness, @shown.profile})}
                domain={@domain}
              />
              <.lamp :if={@setting.mode == :auto} id="image-gen-auto" kind="quiet" variant={:text}>
                Auto
              </.lamp>
          <% end %>
        </p>
        <p id="image-gen-caption" class="text-meta text-pretty text-graphite">
          <%= if @setting.mode == :custom and Domains.disabled?(@domains, {@shown.harness, @shown.profile}) do %>
            This profile is disabled. Enable it or choose another profile to make images.
          <% else %>
            {image_gen_caption(@setting, @shown)}
          <% end %>
        </p>
      </div>
      <.image_gen_sheet :if={@editing} domains={@domains} image_gen={@image_gen} editing={@editing} />
    </article>
    """
  end

  defp image_gen_caption(%{mode: :off}, _shown),
    do: "Agents cannot make images. Turn it on to let them make one when you ask."

  defp image_gen_caption(%{mode: :auto}, _shown),
    do:
      "Agents make images on your own subscription. Auto picks Codex first, then Grok, on a login of the thread's own domain when there is one."

  defp image_gen_caption(_setting, _shown),
    do: "Agents make images on this profile's subscription."

  attr :image_gen, :map, required: true
  attr :domains, :map, required: true
  attr :editing, :any, required: true

  # The picker: Auto with the profile it runs on now, each profile that can
  # make images as its harness's mark and name and its tag, a refused one
  # greyed with its reason, then Off; then Save. A list in the sheet, never
  # a menu over it, so nothing runs past the sheet's box.
  defp image_gen_sheet(assigns) do
    auto = assigns.image_gen.auto

    assigns =
      assign(
        assigns,
        :auto,
        auto &&
          Map.put(
            auto,
            :domain,
            Domains.mapped_domain(assigns.domains, {auto.harness, auto.profile}) || :work
          )
      )

    ~H"""
    <.sheet
      id="image-gen-sheet"
      width={:panel}
      desk={:popover}
      anchor="#image-gen-change"
      trigger="#image-gen-change"
      follow
      close="image-gen-close"
      pad={false}
      class="max-desk:max-h-11/12"
      role="dialog"
      aria-labelledby="image-gen-sheet-title"
    >
      <h2
        id="image-gen-sheet-title"
        class="shrink-0 px-4 pt-1 pb-3 text-body font-semibold text-ink desk:px-3.5 desk:pt-3.5"
      >
        Image generation
      </h2>
      <div
        id="image-gen-sheet-body"
        class="grid min-h-0 flex-1 content-start gap-4 overflow-y-auto overscroll-contain px-4 desk:max-h-house-picker desk:px-3.5"
      >
        <.radio_list id="image-gen-runs-on" legend="Makes images with">
          <.radio_card
            id="image-gen-auto-choice"
            name="image-gen-runs-on"
            value="auto"
            description={if(@auto == nil, do: "No profile on this machine can make images yet.")}
            checked={@editing == :auto}
            in_list
            phx-click={JS.push("image-gen-pick", value: %{mode: "auto"})}
          >
            <span class="block font-semibold text-ink">Auto</span>
            <span
              :if={@auto}
              id="image-gen-auto-uses"
              class="mt-0.5 flex min-w-0 flex-wrap items-center gap-x-2 gap-y-1 text-meta text-graphite"
            >
              Using
              <OnticWeb.ThreadComponents.pair
                harness={@auto.harness}
                profile={@auto.profile}
                account={Ontic.Logins.name({@auto.harness, @auto.profile})}
                domain={@auto.domain}
              />
            </span>
          </.radio_card>
          <.radio_card
            :for={choice <- @image_gen.choices}
            id={"image-gen-runs-on-#{choice.harness}-#{choice.profile}"}
            name="image-gen-runs-on"
            value={"#{choice.harness}:#{choice.profile}"}
            checked={@editing == {choice.harness, choice.profile}}
            in_list
            phx-click={
              JS.push("image-gen-pick",
                value: %{mode: "custom", harness: choice.harness, profile: choice.profile}
              )
            }
          >
            <OnticWeb.ThreadComponents.pair
              harness={choice.harness}
              profile={choice.profile}
              account={choice.account}
              domain={choice.domain}
            />
          </.radio_card>
          <.radio_card
            id="image-gen-off-choice"
            name="image-gen-runs-on"
            value="off"
            description="Agents cannot make images."
            checked={@editing == :off}
            in_list
            phx-click={JS.push("image-gen-pick", value: %{mode: "off"})}
          >
            Off
          </.radio_card>
        </.radio_list>
      </div>
      <div class="mt-3 flex shrink-0 flex-wrap items-center justify-end gap-2 border-t border-line px-4 pt-3 pb-safe-sheet desk:p-3.5">
        <.button id="image-gen-cancel" type="button" intent={:tertiary} phx-click="image-gen-close">
          Cancel
        </.button>
        <.button
          id="image-gen-save"
          type="button"
          intent={:primary}
          phx-click="image-gen-save"
          phx-disable-with="Saving"
        >
          Save setting
        </.button>
      </div>
    </.sheet>
    """
  end

  @doc """
  A harness's card: the profiles the host has, then the ones only the
  domain table maps, which a host without profiles leaves out, each with its mapped domain and whether it is here. Profiles
  signed in to the same account make one row, with their `names`.
  """
  @spec profile_card(atom(), map(), Domains.snapshot()) :: %{harness: atom(), rows: [map()]}
  def profile_card(harness, host, domains) do
    installed = Map.get(host.profiles, harness, [])

    mapped =
      for {{^harness, name}, _domain} <- domains.profiles,
          host[:profileless?] != true,
          not Enum.any?(installed, &Ontic.Runtime.Profiles.same_login?(harness, &1, name)),
          do: name

    mapped = if harness == :antigravity, do: Enum.take(Enum.sort(mapped), 1), else: mapped

    rows =
      for name <- installed ++ Enum.sort(mapped) do
        %{
          harness: harness,
          name: name,
          domain: Domains.mapped_domain(domains, {harness, name}),
          disabled: Domains.disabled?(domains, {harness, name}),
          note: get_in(domains, [:settings, {harness, name}, :note]),
          here?: name in installed,
          kept?: harness == :antigravity and Domains.Antigravity.kept?(),
          account: Ontic.HostCatalog.account(host, harness, name)
        }
      end

    %{harness: harness, rows: by_account(rows)}
  end

  # One row for the profiles signed in to one account, with all their names.
  defp by_account(rows) do
    same = Enum.group_by(rows, &account_key/1)

    for row <- Enum.uniq_by(rows, &account_key/1) do
      all = same[account_key(row)]

      Map.merge(row, %{
        names: Enum.map(all, & &1.name),
        disabled: Enum.all?(all, & &1.disabled),
        note: Enum.find_value(all, & &1.note)
      })
    end
  end

  defp account_key(%{account: %{key: key}}) when is_binary(key), do: key
  defp account_key(row), do: {:profile, row.name}

  defp limits_error(%AsyncResult{loading: nil, failed: nil, result: entries})
       when is_list(entries) do
    # As on Usage, a missing meter means the limits are unknown.
    errors =
      for %{harness: h, error: error} <- entries,
          error not in [nil, "agent-usage is not on PATH"],
          do: {h, error}

    if errors != [], do: errors
  end

  defp limits_error(%AsyncResult{failed: reason}), do: reason
  defp limits_error(nil), do: nil

  defp limits_by_profile(%AsyncResult{ok?: true, result: harnesses}) when is_list(harnesses) do
    for %{profiles: profiles} <- harnesses,
        profile <- profiles,
        into: %{},
        do: {{profile.harness, profile.profile}, profile}
  end

  defp limits_by_profile(_loading), do: %{}

  # Before the first scan nothing says a profile is missing.
  defp here?(row, host), do: row.here? or host.checked_at == nil

  defp profile_id(harness, name), do: "profile-" <> profile_key(harness, name)

  defp profile_pins(%{harness: h, names: names}, pins, house, image) do
    agents = Enum.flat_map(names, &Map.get(pins, {h, &1}, []))

    [
      if(house && house.pick.saved? && house.pick.harness == h && house.pick.profile in names,
        do: "House"
      ),
      if(
        image && image.setting.mode == :custom && image.setting.harness == h &&
          image.setting.profile in names,
        do: "Image generation"
      ),
      case length(agents) do
        0 -> nil
        1 -> "1 agent"
        n -> "#{n} agents"
      end
    ]
    |> Enum.reject(&is_nil/1)
  end

  attr :work_only, :boolean, required: true
  attr :pins, :list, required: true
  attr :row, :map, required: true
  attr :editing, :boolean, required: true
  attr :window, :map, default: nil

  defp profile_row(assigns) do
    row = assigns.row

    assigns =
      assign(assigns,
        id: profile_id(row.harness, row.name),
        form: to_form(%{"note" => row.note}),
        week: week_left(assigns.window),
        state:
          cond do
            row.disabled -> nil
            row.account -> if(row.account.signed_in?, do: :signed_in, else: :signed_out)
            assigns.window && assigns.window.error -> :signed_out
            assigns.window -> :signed_in
            true -> nil
          end,
        usage_path: usage_path(row.harness, row.name)
      )

    ~H"""
    <li
      id={@id}
      data-profile-row
      class="flex flex-wrap items-center gap-x-2 gap-y-2 desk:px-4 py-3"
    >
      <div class="flex min-w-0 grow basis-64 flex-col gap-0.5">
        <p class="flex min-w-0 flex-wrap items-center gap-1.5">
          <.domain_mark domain={@row.domain || :work} />
          <span
            class="min-w-0 grow basis-40 text-body-sm font-semibold wrap-anywhere text-ink"
            data-profile={@row.name}
          >
            {(@row.account && @row.account.name) || @row.name}
          </span>
          <span :if={@row.disabled} class="text-meta text-graphite">Disabled</span>
          <span
            :if={@work_only and String.downcase(domain_word(@row.domain || :work)) != @row.name}
            class="shrink-0 text-meta text-graphite"
            data-domain-word
          >
            {domain_word(@row.domain || :work)}
          </span>
        </p>
        <p
          :if={@state}
          id={@id <> "-state"}
          class="flex flex-wrap items-center gap-x-2 gap-y-0.5 text-meta text-graphite"
        >
          <span :if={@state == :signed_out} id={@id <> "-signin"}>Not signed in</span>
          <span :if={@state == :signed_in} id={@id <> "-signin"} class="min-w-0 wrap-anywhere">
            {if @row.account && @row.account.name,
              do: "Signed in, #{profile_words(@row.names)}",
              else: "Signed in"}
          </span>
          <.link
            :if={@state == :signed_in and @week}
            navigate={@usage_path}
            id={@id <> "-week"}
            class="inline-flex min-h-(--o-hit) items-center text-ink-2 underline decoration-line-strong underline-offset-2 hover:text-ink desk:min-h-0"
          >
            {@week}% of the week left
          </.link>
        </p>
        <p
          :if={@row.kept?}
          id={@id <> "-kept"}
          class="flex flex-wrap items-center gap-x-2 gap-y-0.5 text-meta text-graphite"
        >
          This machine still holds something personal, so this login is Personal.
          <.button
            id={@id <> "-make-work"}
            type="button"
            intent={:tertiary}
            size="sm"
            phx-click="map-profile"
            phx-value-harness={@row.harness}
            phx-value-profile={@row.name}
            phx-value-domain="work"
            class="-ml-3"
          >
            Change to Work
          </.button>
        </p>
        <p :if={@pins != []} id={@id <> "-pins"} class="text-meta text-graphite">
          Pinned by {Enum.join(@pins, ", ")}
        </p>
        <div :if={!@editing} class="flex flex-wrap items-center gap-x-2">
          <p :if={@row.note} id={@id <> "-summary"} class="min-w-0 text-meta wrap-anywhere text-ink-2">
            {@row.note}
          </p>
          <.button
            id={@id <> "-edit-note"}
            type="button"
            intent={:tertiary}
            size="sm"
            class={is_nil(@row.note) && "-ml-3"}
            aria-controls={@id <> "-note"}
            aria-expanded="false"
            phx-click="edit-note"
            phx-value-harness={@row.harness}
            phx-value-profile={@row.name}
          >
            {if @row.note, do: "Edit note", else: "Add note"}
          </.button>
        </div>
      </div>
      <div class="flex max-w-full grow flex-wrap items-center justify-end gap-2">
        <.segmented
          :if={!@work_only}
          id={@id <> "-domain"}
          label={"Domain for " <> @row.name}
          value={@row.domain}
          name="domain"
          on_pick="map-profile"
          phx-value-harness={@row.harness}
          phx-value-profile={@row.name}
          options={[%{value: :personal, label: "Personal"}, %{value: :work, label: "Work"}]}
          class="shrink-0 max-desk:mr-auto"
          size="sm"
        />
        <.button
          id={@id <> "-toggle"}
          type="button"
          intent={:secondary}
          size="sm"
          phx-click="profile-toggle"
          phx-value-disabled={to_string(!@row.disabled)}
          phx-value-harness={@row.harness}
          phx-value-profile={@row.name}
        >
          {if @row.disabled, do: "Enable", else: "Disable"}
        </.button>
        <.icon_button
          id={@id <> "-more"}
          icon="hero-ellipsis-horizontal-mini"
          label={"Open menu for " <> @row.name}
          size="sm"
          expanded={false}
          data-row-menu
          aria-haspopup="menu"
        />
      </div>
      <.form
        for={@form}
        id={@id <> "-note"}
        phx-submit="profile-note"
        phx-value-harness={@row.harness}
        phx-value-profile={@row.name}
        hidden={!@editing}
        class="order-last w-full"
      >
        <div class="flex flex-wrap items-center justify-end gap-2">
          <div class="min-w-0 grow basis-full desk:basis-56">
            <.input
              field={@form[:note]}
              id={@id <> "-text"}
              data-saved={if @editing, do: @row.note || ""}
              placeholder="Optional note"
              aria-label={"Note for " <> @row.name}
            />
          </div>
          <div :if={@editing} class="flex items-center gap-2">
            <.button
              id={@id <> "-cancel"}
              type="reset"
              size="sm"
              intent={:tertiary}
              phx-mounted={JS.focus(to: "#" <> @id <> "-text")}
              phx-click="cancel-note"
            >
              Cancel
            </.button>
            <.button
              id={@id <> "-save"}
              type="submit"
              size="sm"
              intent={:secondary}
              phx-disable-with="Saving"
            >
              Save note
            </.button>
          </div>
        </div>
      </.form>
    </li>
    """
  end

  defp profile_words([name]), do: "profile #{name}"
  defp profile_words(names), do: "profiles #{Enum.join(names, ", ")}"

  attr :harness, :atom, required: true
  attr :rows, :list, required: true

  # The profiles only the domain table knows, on one closing line. Each
  # keeps its menu, so its domain can change before it comes back.
  defp missing_profiles(assigns) do
    ~H"""
    <li
      id={"profiles-#{@harness}-missing"}
      class="flex flex-wrap items-center gap-x-2 gap-y-1 desk:px-4 py-2.5 text-meta text-graphite"
    >
      <span>Not on this machine:</span>
      <button
        :for={row <- @rows}
        id={profile_id(@harness, row.name)}
        type="button"
        data-control
        data-profile-row
        data-row-menu
        aria-haspopup="menu"
        aria-label={"Open menu for " <> row.name}
        class="inline-flex min-h-(--o-hit) max-w-full cursor-pointer items-center rounded-sm hover:bg-hover desk:min-h-0"
      >
        <.profile_tag profile={row.name} domain={row.domain} class="max-w-full wrap-anywhere" />
      </button>
    </li>
    """
  end

  @doc "A selector-safe key for a harness profile."
  def profile_key(harness, name), do: "#{harness}-#{Base.encode16(name, case: :lower)}"

  @doc "The Usage fragment for a harness profile."
  def usage_anchor(harness, name), do: "usage-" <> profile_key(harness, name)

  defp usage_path(harness, name), do: "/usage#" <> usage_anchor(harness, name)

  @doc """
  What the menu of the profile row `dom` needs, from the cards the tab
  draws: the profile, its domain and where its usage is; nil when no row
  has that id. `params` hold the point and the button it opened from.
  """
  @spec profile_ctx([map()], map()) :: map() | nil
  def profile_ctx(cards, %{"row" => dom} = params) do
    row =
      Enum.find_value(cards, fn card ->
        Enum.find(card.rows, &(profile_id(&1.harness, &1.name) == dom))
      end)

    if row do
      %{
        opener: opener(params["opener"], dom),
        x: point(params["x"]),
        y: point(params["y"]),
        up: if(is_number(params["up"]), do: point(params["up"])),
        harness: row.harness,
        profile: row.name,
        here?: row.here? and not row.disabled,
        domain: row.domain || :work,
        usage: usage_path(row.harness, row.name)
      }
    end
  end

  # The row's own button, and never an id the browser made up.
  defp opener(opener, dom), do: if(opener == dom <> "-more", do: opener, else: dom)

  defp point(value) when is_number(value), do: round(value)
  defp point(_value), do: 0

  attr :ctx, :map, required: true

  defp profile_menu(assigns) do
    ~H"""
    <.context_menu
      id="profile-ctx-menu"
      label={"Actions for " <> @ctx.profile}
      x={@ctx.x}
      y={@ctx.y}
      up={@ctx.up}
      close="ctx_close"
      opener={@ctx.opener}
    >
      <:item
        :if={@ctx.here?}
        id="profile-ctx-usage"
        icon="hero-chart-bar-mini"
        navigate={@ctx.usage}
      >
        See usage
      </:item>
      <:item
        :if={@ctx.domain == :personal}
        id="profile-ctx-work"
        icon={domain_icon(:work)}
        on_pick={
          JS.push("map-profile",
            value: %{harness: @ctx.harness, profile: @ctx.profile, domain: "work"}
          )
        }
      >
        Use for work
      </:item>
      <:item
        :if={@ctx.domain == :work}
        id="profile-ctx-personal"
        icon={domain_icon(:personal)}
        on_pick={
          JS.push("map-profile",
            value: %{harness: @ctx.harness, profile: @ctx.profile, domain: "personal"}
          )
        }
      >
        Use for personal
      </:item>
      <:item
        id="profile-ctx-copy"
        separated
        icon="hero-document-duplicate-mini"
        copy={@ctx.profile}
        on_pick={JS.push("shell_copied", value: %{what: "profile"})}
      >
        Copy name
      </:item>
    </.context_menu>
    """
  end

  @doc """
  The whole percent of the week a profile has left, from its 7d window,
  or nil when it reports none.
  """
  @spec week_left(map() | nil) :: non_neg_integer() | nil
  def week_left(%{windows: windows}) do
    case Enum.find(windows, &(&1.window == "7d" and is_number(&1.used))) do
      nil -> nil
      window -> max(100 - Ontic.Usage.Pace.percent(window), 0)
    end
  end

  def week_left(_none), do: nil

  # A DOM-safe piece of an id, as /usage's ids write a profile.
  attr :adding, :map, required: true
  attr :harnesses, :list, required: true
  attr :host, :map, required: true

  # Add a profile: Ontic writes no profile, so it shows the profile manager
  # commands that make one and checks the host again.
  defp add_profile(assigns) do
    assigns = assign(assigns, :commands, add_commands(assigns.adding))

    ~H"""
    <.sheet
      id="add-profile-sheet"
      desk={:popover}
      anchor="#add-profile"
      trigger="#add-profile"
      follow
      close="close-add-profile"
      role="dialog"
      aria-labelledby="add-profile-title"
    >
      <div class="grid grid-cols-1 gap-4">
        <h2 id="add-profile-title" class="text-body font-semibold text-ink">Add a profile</h2>
        <.segmented
          id="add-profile-harness"
          label="Harness"
          value={@adding.harness}
          name="harness"
          on_pick="add-profile-harness"
          wrap
          options={for h <- @harnesses, do: %{value: h, label: harness_text(h), harness: h}}
        />
        <.form
          :if={@adding.harness != :grok}
          for={to_form(%{"name" => @adding.name})}
          id="add-profile-form"
          phx-change="add-profile-name"
          phx-submit="add-profile-name"
        >
          <.input
            id="add-profile-name"
            name="name"
            value={@adding.name}
            label="Profile name"
            autocomplete="off"
            spellcheck="false"
            placeholder="work2"
            phx-debounce="100"
          />
        </.form>
        <p :if={@adding.harness == :grok} class="text-body-sm text-ink-2">
          Grok has one profile, personal.
        </p>
        <div class="grid grid-cols-1 gap-1.5">
          <p class="text-meta text-graphite">Run these in a terminal on {Paths.this_machine()}.</p>
          <.commands id="add-profile-commands" commands={@commands} />
        </div>
        <div class="flex flex-wrap items-center justify-between gap-2">
          <p id="add-profile-checked" class="text-meta text-graphite">
            <%= if @host.scanning? do %>
              Checking {Paths.this_machine()}.
            <% else %>
              New profiles show here after a check.
            <% end %>
          </p>
          <.button
            id="add-profile-check"
            type="button"
            intent={:secondary}
            size="sm"
            phx-click="check-profiles"
            disabled={@host.scanning?}
          >
            <.icon name="hero-arrow-path-mini" class="size-4" /> Check now
          </.button>
        </div>
      </div>
    </.sheet>
    """
  end

  @doc """
  The profile manager commands that make a profile named `name` on
  `harness` and sign it in, each with what it does. A name that is not a
  plain lowercase name reads `<name>`.
  """
  @spec add_commands(%{harness: atom(), name: String.t()}) :: [{String.t(), String.t()}]
  def add_commands(%{harness: :grok}) do
    [
      {"grok-profile create personal", "Make the profile"},
      {"GROK_HOME=$HOME/.grok-personal grok", "Sign in once"}
    ]
  end

  def add_commands(%{harness: harness, name: name}) do
    name = if Regex.match?(~r/\A[a-z0-9][a-z0-9-]{0,31}\z/, name), do: name, else: "<name>"

    sign_in =
      case harness do
        :claude -> "CLAUDE_CONFIG_DIR=$HOME/.claude-#{name} claude"
        :codex -> "CODEX_HOME=$HOME/.codex-#{name} codex login"
      end

    [{"#{harness}-profile create #{name}", "Make the profile"}, {sign_in, "Sign in once"}]
  end

  ## mcpd

  @doc """
  mcpd's state on this machine: `:off` when its switch is off, else from
  the poller: `:connected`, `{:unreachable, message}` or `:checking`.
  """
  @spec daemon(map(), term()) :: :off | :connected | :checking | {:unreachable, String.t()}
  def daemon(%{mcpd_off?: true}, _status), do: :off
  def daemon(_host, :ok), do: :connected
  def daemon(_host, {:failing, message}), do: {:unreachable, message}
  def daemon(_host, _starting), do: :checking

  attr :daemon, :any, required: true
  attr :id, :string, required: true

  defp daemon_lamp(%{daemon: :connected} = assigns),
    do: ~H|<.lamp kind="live" variant={:text} id={@id}>Connected</.lamp>|

  defp daemon_lamp(%{daemon: :off} = assigns),
    do: ~H|<.lamp kind="quiet" variant={:text} id={@id}>Switched off</.lamp>|

  defp daemon_lamp(%{daemon: :checking} = assigns),
    do: ~H|<.lamp kind="quiet" variant={:text} id={@id}>Checking</.lamp>|

  defp daemon_lamp(%{daemon: {:unreachable, message}} = assigns) do
    assigns = assign(assigns, :message, message)

    ~H"""
    <.failure
      id={@id}
      failure={%{what: "mcpd", error: @message, modules: ["Ontic.Mcpd.Poller"]}}
    >
      Unreachable. {@message}
    </.failure>
    """
  end

  ## Skills

  @doc """
  The shared skills, filtered by `q` and grouped Active, Manual only and
  Hidden in Ontic, and the open skill's drawer. A skill a reporting peer
  lacks reads "Missing on" that machine, and with `drift` only those show
  (ontic.web.shell.req.instances_drift).
  """
  attr :host, :map, required: true
  attr :hidden, :list, required: true
  attr :pins, :map, required: true
  attr :q, :string, required: true
  attr :item, :string, default: nil
  attr :peers, :list, default: []
  attr :domains, :map, default: %{profiles: %{}}
  attr :drift, :boolean, default: false

  def skills(assigns) do
    skills = assigns.host.skills
    missing = Remote.missing(assigns.peers, :skills, skills, assigns.domains)
    drift = assigns.drift and reporting?(assigns.peers, :skills)

    groups =
      for {key, label, help, rows} <- skill_groups(skills, assigns.hidden, assigns.q),
          rows = if(drift, do: Enum.filter(rows, &missing[&1.name]), else: rows),
          rows != [],
          do: {key, label, help, rows}

    assigns =
      assign(assigns,
        drift: drift,
        groups: groups,
        missing: missing,
        open: assigns.item && Enum.find(skills, &(&1.name == assigns.item))
      )

    ~H"""
    <div id="skills-tab" class="grid grid-cols-1 gap-4">
      <.checked :if={@host.checked_at == nil or @host.stalled} host={@host} />
      <.failure
        :if={@host.skills_error}
        id="skills-error"
        failure={
          %{
            what: "Reading the shared skills",
            error: "#{inspect(@host.skills_error)} at #{@host[:skills_root]}",
            modules: ["Ontic.HostCatalog.Skills"]
          }
        }
      >
        Could not read the shared skills folder.
        <span :if={@host[:skills_root]}>
          It should be at <code class="font-mono wrap-anywhere">{Ontic.Paths.condense(@host.skills_root)}</code>.
        </span>
      </.failure>
      <div
        :if={@host.skills != [] and @host[:skills_root]}
        id="skills-folder"
        class="flex flex-wrap items-baseline gap-x-1.5 px-1 text-meta text-graphite"
      >
        <span>{length(@host.skills)} {plural(length(@host.skills), "skill", "skills")} in</span>
        <ThreadComponents.folder id="skills-folder-path" path={@host.skills_root} />
      </div>
      <.form
        :if={@host.skills != []}
        for={to_form(%{"q" => @q})}
        id="skills-filter"
        phx-change="filter"
        phx-submit="filter"
      >
        <.input
          id="skills-q"
          name="q"
          value={@q}
          type="search"
          bare
          aria-label="Filter skills"
          placeholder="Filter skills"
          autocomplete="off"
          phx-debounce="100"
        />
      </.form>
      <.empty_state
        :if={@host.checked_at != nil and @host.skills == [] and !@host.skills_error}
        id="skills-empty"
        icon="hero-puzzle-piece"
      >
        No shared skills on this machine yet. Skills you add to {Ontic.Compat.HostDefaults.registry()} show here.
      </.empty_state>
      <.drift_head
        :if={@host.skills != []}
        id="skills-drift"
        kind={:skills}
        peers={@peers}
        missing={@missing}
        drift={@drift}
      />
      <p
        :if={@host.skills != [] and @groups == [] and @drift and @q == ""}
        id="skills-no-drift"
        class="px-1 text-body-sm text-graphite"
      >
        Your other machines have every skill here.
      </p>
      <p
        :if={@host.skills != [] and @groups == [] and not (@drift and @q == "")}
        id="skills-no-match"
        class="px-1 text-body-sm text-graphite"
      >
        No skill matches “{@q}”.
      </p>
      <section
        :for={{key, label, help, rows} <- @groups}
        id={"skills-" <> key}
        aria-labelledby={"skills-" <> key <> "-h"}
        class="grid grid-cols-1 gap-2"
      >
        <div class="flex items-center gap-2 px-1">
          <h2 id={"skills-" <> key <> "-h"} class="text-meta font-semibold text-graphite">
            {label}
          </h2>
          <.badge tone={:quiet}>{length(rows)}</.badge>
        </div>
        <p :if={help} class="px-1 text-meta text-graphite">{help}</p>
        <ul class="divide-y divide-line rounded-xl border border-line bg-raised">
          <li :for={skill <- rows}>
            <.link
              patch={tab_path("skills", skill.name)}
              id={"skill-" <> skill.name}
              aria-current={if(@open && @open.name == skill.name, do: "true")}
              class={[
                current_bar(:row),
                "group flex min-h-(--o-row-lg) min-w-0 items-center gap-3 px-4 py-2.5 hover:bg-hover"
              ]}
            >
              <span class="flex min-w-0 flex-1 flex-col gap-0.5">
                <span class="truncate font-mono text-body-sm font-semibold text-ink">
                  {skill.name}
                </span>
                <span :if={skill.description} class="truncate text-meta text-graphite">
                  {skill.description}
                </span>
                <.pinned_line
                  :if={@pins[skill.name]}
                  id={"skill-" <> skill.name <> "-pins"}
                  agents={@pins[skill.name]}
                />
                <.missing_on
                  :if={@missing[skill.name]}
                  id={"skill-" <> skill.name <> "-missing"}
                  peers={@missing[skill.name]}
                />
              </span>
              <.link_lamp link={skill.link} id={"skill-" <> skill.name <> "-link"} />
              <.icon
                name="hero-chevron-right-mini"
                class="size-4 shrink-0 text-icon transition-transform duration-(--o-dur-fast) group-hover:translate-x-0.5"
              />
            </.link>
          </li>
        </ul>
      </section>
      <.skill_sheet
        :if={@open}
        skill={@open}
        group={group_of(@open, @hidden)}
        agents={@pins[@open.name] || []}
      />
    </div>
    """
  end

  @doc """
  The skills matching `q` (in name or description) in their groups, as
  `{key, label, help, skills}`, leaving out an empty group.
  """
  @spec skill_groups([map()], [String.t()], String.t()) :: [
          {String.t(), String.t(), String.t() | nil, [map()]}
        ]
  def skill_groups(skills, hidden, q) do
    q = q |> String.trim() |> String.downcase()
    shown = Enum.filter(skills, &matches?(&1, q))

    [
      {"active", "Active", nil},
      {"manual", "Manual only", "Each runs only when you type its name."},
      {"hidden", "Hidden in Ontic", "Ontic sessions run without these."}
    ]
    |> Enum.map(fn {key, label, help} ->
      {key, label, help, Enum.filter(shown, &(group_of(&1, hidden) == key))}
    end)
    |> Enum.reject(fn {_key, _label, _help, rows} -> rows == [] end)
  end

  defp matches?(_skill, ""), do: true

  defp matches?(skill, q),
    do:
      String.contains?(String.downcase(skill.name), q) or
        String.contains?(String.downcase(skill.description || ""), q)

  defp group_of(skill, hidden) do
    cond do
      skill.name in hidden -> "hidden"
      Map.get(skill, :manual?, false) -> "manual"
      true -> "active"
    end
  end

  attr :link, :atom, default: nil
  attr :id, :string, required: true

  defp link_lamp(%{link: nil} = assigns), do: ~H""

  defp link_lamp(%{link: :broken} = assigns),
    do: ~H|<.lamp kind="stuck" variant={:text} id={@id} class="shrink-0">Missing</.lamp>|

  defp link_lamp(%{link: :worktree} = assigns),
    do: ~H|<.lamp kind="quiet" variant={:text} id={@id} class="shrink-0">Worktree copy</.lamp>|

  attr :id, :string, required: true
  attr :agents, :list, required: true

  # A row's pins: one agent by its mark and name, more by up to three
  # marks and a count.
  defp pinned_line(assigns) do
    ~H"""
    <span id={@id} class="flex min-w-0 items-center gap-1.5 text-meta text-graphite">
      <span class="shrink-0">Pinned by</span>
      <span class="flex shrink-0 items-center -space-x-1">
        <.agent_mark :for={agent <- Enum.take(@agents, 3)} mark={Icon.mark_for(agent)} size={20} />
      </span>
      <span class="truncate">
        {if(match?([_], @agents), do: hd(@agents).name, else: "#{length(@agents)} agents")}
      </span>
    </span>
    """
  end

  attr :skill, :map, required: true
  attr :group, :string, required: true
  attr :agents, :list, required: true

  defp skill_sheet(assigns) do
    ~H"""
    <.sheet
      id="skill-sheet"
      close={JS.patch(tab_path("skills"))}
      desk={:drawer}
      key={@skill.name}
      pad={false}
      class="max-desk:max-h-sheet"
      role="dialog"
      aria-labelledby="skill-sheet-title"
    >
      <.sheet_head id="skill-sheet" icon="hero-puzzle-piece" close={tab_path("skills")}>
        {@skill.name}
      </.sheet_head>
      <div
        id="skill-sheet-body"
        class="flex min-h-0 flex-1 flex-col gap-4 overflow-y-auto overscroll-contain px-4 pt-3.5 pb-safe-sheet desk:pb-4"
      >
        <p :if={@skill.description} class="text-body-sm text-ink">{@skill.description}</p>
        <p :if={@skill.link != :broken} id="skill-sheet-group" class="text-body-sm text-ink-2">
          {group_line(@group, @skill.name)}
        </p>
        <section :if={@skill.link} id="skill-sheet-link" class="grid grid-cols-1 gap-2">
          <.link_lamp link={@skill.link} id="skill-sheet-link-lamp" />
          <p class="text-body-sm text-ink-2">{link_line(@skill.link)}</p>
          <.commands commands={[links_only(), doctor()]} id="skill-sheet-fix" />
          <.diagnose
            :if={@skill.link == :broken}
            id="skill-sheet-diagnose"
            class="justify-self-start"
            failure={broken_skill(@skill, @agents)}
          />
        </section>
        <section :if={@skill[:path]} class="grid grid-cols-1 gap-1.5">
          <h3 class="text-meta font-semibold text-graphite">Folder</h3>
          <.copy_line id="skill-sheet-path" text={@skill.path} />
        </section>
        <.pinned id="skill-sheet-pins" agents={@agents} none="No agent pins it." />
      </div>
    </.sheet>
    """
  end

  defp group_line("active", _name), do: "Agents use it when it fits the task."
  defp group_line("manual", name), do: "Runs only when you type /#{name}."
  defp group_line("hidden", _name), do: "Ontic sessions run without it."

  defp broken_skill(skill, agents) do
    %{
      what: "The shared skill #{skill.name}",
      error:
        "Its link points at a folder that is gone: #{skill[:path] || "no path"}. " <>
          pinned_by(agents),
      records: Enum.map(agents, &{"Agent", &1.slug}),
      modules: ["Ontic.HostCatalog.Skills"]
    }
  end

  defp pinned_by([]), do: "No agent pins it."
  defp pinned_by(agents), do: "Pinned by #{Enum.map_join(agents, ", ", & &1.name)}."

  defp link_line(:broken),
    do: "Its link points at a folder that is gone, so no agent can load it."

  defp link_line(:worktree),
    do: "It links to a worktree's copy, which goes away with that worktree."

  ## MCP

  @doc """
  mcpd's state and its mounts, each with its fence and wiring, and the
  open mount's drawer. A mount a reporting peer lacks reads "Missing on"
  that machine, and with `drift` only those show
  (ontic.web.shell.req.instances_drift).
  """
  attr :host, :map, required: true
  attr :harnesses, :list, default: []
  attr :canaries, :map, default: %{}
  attr :uncited, :map, default: %{}, doc: "Ontic.Tools.Status.uncited/1, by the program's name"
  attr :mcpd, :any, required: true
  attr :pins, :map, required: true
  attr :domains, :map, required: true
  attr :item, :string, default: nil
  attr :peers, :list, default: []
  attr :drift, :boolean, default: false

  attr :servers, :any,
    default: {:ok, []},
    doc: "what Ontic.Mcp.Servers.list/0 answers"

  slot :own_servers, doc: "the switch for the owner's own servers, which reads the database"

  def mounts(assigns) do
    mounts = assigns.host.mounts
    missing = Remote.missing(assigns.peers, :mounts, mounts, assigns.domains)
    drift = assigns.drift and reporting?(assigns.peers, :mounts)

    assigns =
      assign(assigns,
        daemon: daemon(assigns.host, assigns.mcpd),
        drift: drift,
        missing: missing,
        shown: if(drift, do: Enum.filter(mounts, &missing[&1.name]), else: mounts),
        open: assigns.item && Enum.find(mounts, &(&1.name == assigns.item))
      )

    ~H"""
    <div id="mcp-tab" class="grid grid-cols-1 gap-4">
      <.checked :if={@host.checked_at == nil or @host.stalled} host={@host} />
      <section :if={@harnesses != []} aria-labelledby="harnesses-h" class="grid grid-cols-1 gap-2">
        <h2 id="harnesses-h" class="px-1 text-meta font-semibold text-graphite">Harnesses</h2>
        <ul id="harnesses" class={["divide-y divide-line", section_class()]}>
          <li
            :for={harness <- @harnesses}
            id={"harness-#{harness}"}
            class="flex min-h-(--o-row-lg) flex-wrap items-center gap-x-3 gap-y-1 py-2.5 desk:px-4"
          >
            <.harness_name harness={harness} class="text-body-sm" mark="size-4" />
            <div
              :if={Map.has_key?(@canaries, harness)}
              id={"canary-#{harness}"}
              class="min-w-0 wrap-anywhere max-desk:basis-full desk:ml-auto"
            >
              <.canary harness={harness} result={@canaries[harness]} />
            </div>
            <.uncited
              :if={n = @uncited[Atom.to_string(harness)]}
              harness={harness}
              turns={n}
            />
          </li>
        </ul>
        <p class="px-1 text-meta text-graphite">
          Turn a program on or off in <.link
            id="harnesses-switches"
            patch={tab_path("profiles")}
            class="text-ink-2 underline decoration-line-strong underline-offset-2 hover:text-ink"
          >Profiles and models</.link>.
        </p>
      </section>
      <section
        :if={@own_servers != []}
        id="your-mcp-servers"
        class={["grid gap-2 py-4 desk:px-4", section_class()]}
      >
        <div>
          <h2 class="text-body font-semibold text-ink">Your MCP servers</h2>
          <p class="text-meta text-pretty text-graphite">
            The default. Each agent, thread, worker and helper can have its own.
          </p>
        </div>
        {render_slot(@own_servers)}
      </section>

      <div id="mcp-daemon" class="flex flex-wrap items-center gap-x-3 gap-y-1 px-1">
        <h2 class="text-meta font-semibold text-graphite">MCP servers</h2>
        <%!-- What went wrong, with Diagnose, shows once, on Instances. --%>
        <.daemon_lamp :if={!is_tuple(@daemon)} daemon={@daemon} id="mcp-daemon-lamp" />
        <.lamp :if={is_tuple(@daemon)} kind="stuck" variant={:text} id="mcp-daemon-lamp">
          Not connected
        </.lamp>
        <.button
          :if={is_tuple(@daemon) and not Paths.framed?()}
          id="mcp-daemon-why"
          aria-label="See why on Instances"
          patch={tab_path("machines")}
          intent={:tertiary}
          size="xs"
        >
          See why
        </.button>
      </div>
      <.failure
        :if={@host.mounts_error}
        id="mcp-error"
        failure={
          %{
            what: "Reading the MCP servers mcpd serves",
            error: inspect(@host.mounts_error),
            modules: ["Ontic.HostCatalog.Mcp"]
          }
        }
      >
        Ontic could not read which MCP servers mcpd serves, so none of them show here. Ask Operator to find the cause.
      </.failure>
      <.empty_state
        :if={@host.checked_at != nil and @host.mounts == [] and !@host.mounts_error}
        id="mcp-empty"
        icon="hero-server-stack"
      >
        mcpd serves no MCP servers on this machine yet.
      </.empty_state>
      <.drift_head
        :if={@host.mounts != []}
        id="mcp-drift"
        kind={:mounts}
        peers={@peers}
        missing={@missing}
        drift={@drift}
      />
      <p
        :if={@host.mounts != [] and @shown == []}
        id="mcp-no-drift"
        class="px-1 text-body-sm text-graphite"
      >
        Your other machines have every MCP server listed here.
      </p>
      <.row_menus id="mcp-menus" rows="#mounts > li">
        <ul
          :if={@shown != []}
          id="mounts"
          class={["divide-y divide-line", section_class()]}
        >
          <li :for={mount <- @shown} id={"mount-row-" <> mount.name} class="flex items-center">
            <.link
              patch={tab_path("mcp", mount.name)}
              id={"mount-" <> mount.name}
              aria-current={if(@open && @open.name == mount.name, do: "true")}
              class={[
                current_bar(:row),
                "group flex min-h-(--o-row-lg) min-w-0 flex-1 items-center gap-3 px-4 py-2.5 hover:bg-hover"
              ]}
            >
              <span class="flex min-w-0 flex-1 flex-col gap-1">
                <span class="truncate font-mono text-body-sm font-semibold text-ink">
                  {mount.name}
                </span>
                <.fence profiles={mount.profiles} domains={@domains} />
                <.missing_on
                  :if={@missing[mount.name]}
                  id={"mount-" <> mount.name <> "-missing"}
                  peers={@missing[mount.name]}
                />
              </span>
              <.wiring daemon={@daemon} mount={mount} id={"mount-" <> mount.name <> "-wiring"} />
              <.icon
                name="hero-chevron-right-mini"
                class="size-4 shrink-0 text-icon transition-transform duration-(--o-dur-fast) group-hover:translate-x-0.5"
              />
            </.link>
            <.row_menu_button id={"mount-more-" <> mount.name} class="mr-2 desk:hidden" />
          </li>
        </ul>
      </.row_menus>
      <.mount_sheet
        :if={@open}
        mount={@open}
        daemon={@daemon}
        domains={@domains}
        profileless?={@host.profileless?}
        agents={@pins[@open.name] || []}
      />
      <.local_servers servers={@servers} />
    </div>
    """
  end

  attr :servers, :any, required: true

  defp local_servers(assigns) do
    ~H"""
    <section id="local-servers" aria-labelledby="local-servers-h" class="mt-2 grid gap-2">
      <div class="flex items-center justify-between gap-2 px-1">
        <h2 id="local-servers-h" class="text-meta font-semibold text-graphite">
          Local MCP servers
        </h2>
        <.button id="add-mcp-server" intent={:secondary} size="sm" phx-click="mcp-server">
          <.icon name="hero-plus-mini" class="size-4" /> Add a server
        </.button>
      </div>
      <%= case @servers do %>
        <% {:error, text} -> %>
          <.field_error>{text}</.field_error>
        <% {:ok, []} -> %>
          <p id="local-servers-empty" class="px-1 text-body-sm text-graphite">
            Add a server that runs on this machine, and agents can read with its tools.
          </p>
        <% {:ok, servers} -> %>
          <ul class={["divide-y divide-line", section_class()]}>
            <li :for={server <- servers}>
              <button
                type="button"
                id={"mcp-server-" <> server.name}
                phx-click="mcp-server"
                phx-value-name={server.name}
                class="group flex min-h-(--o-row-lg) w-full min-w-0 items-center gap-3 px-4 py-2.5 text-left hover:bg-hover"
              >
                <span class="flex min-w-0 flex-1 flex-col gap-1">
                  <span class="truncate font-mono text-body-sm font-semibold text-ink">
                    {server.name}
                  </span>
                  <span class="flex flex-wrap items-center gap-2 text-meta text-graphite">
                    <.domain_tag :for={domain <- server.domains} domain={domain} />
                    {map_size(server.reads)} {plural(map_size(server.reads), "read", "reads")}
                  </span>
                </span>
                <.icon name="hero-chevron-right-mini" class="size-4 shrink-0 text-icon" />
              </button>
            </li>
          </ul>
      <% end %>
    </section>
    """
  end

  @doc """
  A mount's wiring: wired (Connected) when mcpd is connected and serves it
  to every profile, fenced (Some profiles) when it serves only some, not
  wired (Not connected) while mcpd is off or unreachable, and nothing
  while the first check runs.
  """
  @spec wiring(term(), map()) :: :wired | :fenced | :not_wired | nil
  def wiring(daemon, _mount) when daemon == :off or is_tuple(daemon), do: :not_wired
  def wiring(:connected, %{profiles: profiles}) when is_list(profiles), do: :fenced
  def wiring(:connected, _mount), do: :wired
  def wiring(_checking, _mount), do: nil

  attr :daemon, :any, required: true
  attr :mount, :map, required: true
  attr :id, :string, required: true

  defp wiring(assigns) do
    assigns = assign(assigns, :state, wiring(assigns.daemon, assigns.mount))

    ~H"""
    <.lamp :if={@state == :wired} kind="live" variant={:text} id={@id} class="shrink-0">
      Connected
    </.lamp>
    <.lamp :if={@state == :fenced} kind="quiet" variant={:text} id={@id} class="shrink-0">
      Some profiles
    </.lamp>
    <.lamp :if={@state == :not_wired} kind="quiet" variant={:text} id={@id} class="shrink-0">
      Not connected
    </.lamp>
    """
  end

  attr :profiles, :any, required: true
  attr :domains, :map, required: true

  defp fence(%{profiles: nil} = assigns),
    do: ~H|<span class="text-meta text-graphite">Every profile</span>|

  defp fence(%{profiles: []} = assigns),
    do: ~H|<span class="text-meta text-graphite">No profile</span>|

  defp fence(assigns) do
    assigns = assign(assigns, :who, Enum.map(assigns.profiles, &fence_entry/1))

    ~H"""
    <span class="flex flex-wrap items-center gap-x-2.5 gap-y-1 text-meta">
      <span :for={{harness, profile} <- @who} class="inline-flex items-center gap-1.5">
        <.harness_name :if={is_atom(harness) and harness != nil} harness={harness} />
        <.ontic_name :if={harness == "Ontic"} />
        <span :if={is_binary(harness) and harness != "Ontic"} class="text-graphite">{harness}</span>
        <.profile_tag profile={profile} domain={fence_domain(@domains, harness, profile)} />
      </span>
    </span>
    """
  end

  # A harness profile's domain; Ontic's own sessions name a profile it shares
  # with a harness, so theirs reads from the first harness that maps it.
  defp fence_domain(_domains, nil, _profile), do: nil

  defp fence_domain(domains, harness, profile) when is_atom(harness),
    do: Domains.mapped_domain(domains, {harness, profile})

  defp fence_domain(domains, _ontic, profile),
    do: Enum.find_value(@harnesses, &Domains.mapped_domain(domains, {&1, profile}))

  # Ontic's name after its mark, the glyph of ShellComponents.brand/1 drawn
  # at a harness mark's size.
  defp ontic_name(assigns) do
    ~H"""
    <span
      class="inline-flex shrink-0 items-baseline gap-1.5 font-semibold text-ink"
      data-harness="ontic"
      phx-no-format
    ><svg class="inline-block size-3.5 shrink-0 self-center" viewBox="0 0 24 24" aria-hidden="true" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><circle cx="7" cy="7.5" r="3.2" /><path d="M17 3.8l3.4 3.4-3.4 3.4-3.4-3.4z" /><path d="M12 14.2l3.6 6.1H8.4z" /><path d="M9.6 9.6l2 4M15.1 9.3l-2 4.2M10.2 7.4h3.4" /></svg>Ontic</span>
    """
  end

  # A fence entry <harness>-<profile> as {harness, profile}: claude-work
  # is {:claude, "work"}, ontic-work {"Ontic", "work"}.
  defp fence_entry(entry) do
    case String.split(entry, "-", parts: 2) do
      [harness, profile] -> {Grid.harness(harness) || String.capitalize(harness), profile}
      [_one] -> {nil, entry}
    end
  end

  attr :mount, :map, required: true
  attr :daemon, :any, required: true
  attr :domains, :map, required: true
  attr :profileless?, :boolean, required: true
  attr :agents, :list, required: true

  defp mount_sheet(assigns) do
    ~H"""
    <.sheet
      id="mount-sheet"
      close={JS.patch(tab_path("mcp"))}
      desk={:drawer}
      key={@mount.name}
      pad={false}
      class="max-desk:max-h-sheet"
      role="dialog"
      aria-labelledby="mount-sheet-title"
    >
      <.sheet_head id="mount-sheet" icon="hero-server-stack" close={tab_path("mcp")}>
        {@mount.name}
      </.sheet_head>
      <div
        id="mount-sheet-body"
        class="flex min-h-0 flex-1 flex-col gap-4 overflow-y-auto overscroll-contain px-4 pt-3.5 pb-safe-sheet desk:pb-4"
      >
        <div class="flex flex-wrap items-center gap-x-3 gap-y-1">
          <.wiring daemon={@daemon} mount={@mount} id="mount-sheet-wiring" />
          <span class="text-body-sm text-ink-2">{wiring_line(wiring(@daemon, @mount))}</span>
        </div>
        <section class="grid grid-cols-1 gap-1.5">
          <h3 class="text-meta font-semibold text-graphite">Serves</h3>
          <.fence profiles={@mount.profiles} domains={@domains} />
        </section>
        <.pinned id="mount-sheet-pins" agents={@agents} none="No agent pins it." />
        <section class="grid grid-cols-1 gap-1.5">
          <h3 class="text-meta font-semibold text-graphite">If an agent does not get it</h3>
          <.commands
            id="mount-sheet-fix"
            commands={[codex_wiring(@profileless?, @mount.name), links_only(), doctor()]}
          />
        </section>
      </div>
    </.sheet>
    """
  end

  defp wiring_line(:wired), do: "mcpd serves it to every profile."
  defp wiring_line(:fenced), do: "mcpd serves it only to the profiles below."
  defp wiring_line(:not_wired), do: "No agent gets it until mcpd is back."
  defp wiring_line(nil), do: "Checking mcpd."

  ## Drift across machines

  attr :id, :string, required: true
  attr :kind, :atom, required: true, values: [:skills, :mounts]
  attr :peers, :list, required: true
  attr :missing, :map, required: true
  attr :drift, :boolean, required: true

  # The tab head's All or Drift choice with a count of what drifted, once a
  # peer reports; then a line for each peer that cannot say, so a peer out
  # of reach or on an older release never reads as missing everything.
  defp drift_head(assigns) do
    catalogs = for peer <- assigns.peers, do: {peer.name, Remote.catalog(peer, assigns.kind)}

    assigns =
      assign(assigns,
        reporting?: reporting?(assigns.peers, assigns.kind),
        notes: for({name, c} <- catalogs, c == :older or match?({:offline, _}, c), do: {name, c})
      )

    ~H"""
    <div
      :if={@reporting? or @notes != []}
      id={@id}
      class="grid grid-cols-1 gap-2 px-1"
    >
      <div :if={@reporting?} class="flex items-center gap-2">
        <.segmented
          id={@id <> "-show"}
          label="Show"
          value={if(@drift, do: "drift", else: "all")}
          name="show"
          on_pick="drift-filter"
          size="sm"
          options={[%{value: "all", label: "All"}, %{value: "drift", label: "Drift"}]}
        />
        <.badge tone={:quiet} id={@id <> "-count"}>{map_size(@missing)}</.badge>
        <span class="sr-only">{drift_words(map_size(@missing), @kind)}</span>
      </div>
      <p
        :for={{name, catalog} <- @notes}
        id={@id <> "-note-" <> name}
        class="flex flex-wrap items-center gap-x-1.5 gap-y-1 text-meta text-graphite"
      >
        <.instance_tag name={name} />
        <span>{catalog_note(catalog, @kind)}</span>
      </p>
    </div>
    """
  end

  # Whether a peer reports `kind` now. Drift filters rows only then, so a
  # peer going quiet while Drift is on brings every row back.
  defp reporting?(peers, kind),
    do: Enum.any?(peers, &match?({:reporting, _names}, Remote.catalog(&1, kind)))

  defp drift_words(1, :skills), do: "1 skill drifted"
  defp drift_words(n, :skills), do: "#{n} skills drifted"
  defp drift_words(1, :mounts), do: "1 MCP server drifted"
  defp drift_words(n, :mounts), do: "#{n} MCP servers drifted"

  @doc """
  What the tab head says of a peer that cannot report: an older release
  reports no skills or mounts, and an offline one says when it last did.
  """
  @spec catalog_note(term(), :skills | :mounts) :: String.t()
  def catalog_note(:older, :skills), do: "does not report skills yet"
  def catalog_note(:older, :mounts), do: "runs a version that does not report its MCP servers"
  def catalog_note({:offline, nil}, _kind), do: "has not reported yet"
  def catalog_note({:offline, at}, _kind), do: "last reported #{Ontic.Stamp.at(at)}"

  attr :id, :string, required: true
  attr :peers, :list, required: true

  defp missing_on(assigns) do
    ~H"""
    <span id={@id} class="flex flex-wrap items-center gap-x-1.5 gap-y-1 text-meta text-graphite">
      <span>Missing on</span>
      <.instance_tag :for={name <- @peers} name={name} />
    </span>
    """
  end

  ## Shared drawer parts

  attr :id, :string, required: true
  attr :icon, :string, required: true
  attr :close, :string, required: true
  slot :inner_block, required: true

  defp sheet_head(assigns) do
    ~H"""
    <header class="flex shrink-0 items-center gap-2.5 border-b border-line px-4 pt-2 pb-3 desk:pt-3.5">
      <span class="grid size-8 shrink-0 place-items-center rounded-md bg-well" aria-hidden="true">
        <.icon name={@icon} class="size-4 text-icon" />
      </span>
      <h2
        id={@id <> "-title"}
        class="min-w-0 flex-1 truncate font-mono text-title font-semibold text-ink"
      >
        {render_slot(@inner_block)}
      </h2>
      <.icon_button
        patch={@close}
        id={@id <> "-close"}
        icon="hero-x-mark-mini"
        label="Close"
        size="sm"
      />
    </header>
    """
  end

  attr :id, :string, required: true
  attr :agents, :list, required: true
  attr :none, :string, required: true

  defp pinned(assigns) do
    ~H"""
    <section id={@id} class="grid grid-cols-1 gap-1.5">
      <h3 class="text-meta font-semibold text-graphite">Pinned by</h3>
      <p :if={@agents == []} class="text-body-sm text-graphite">{@none}</p>
      <ul :if={@agents != []} class="grid grid-cols-1 gap-1">
        <li :for={agent <- @agents}>
          <.link
            navigate={"/agents/" <> agent.slug}
            id={@id <> "-" <> agent.slug}
            class="flex min-h-(--o-hit) items-center gap-2 rounded-md px-1 text-body-sm text-ink hover:bg-hover desk:min-h-(--o-control-sm)"
          >
            <.agent_mark mark={Icon.mark_for(agent)} size={20} />
            <span class="min-w-0 truncate">{agent.name}</span>
          </.link>
        </li>
      </ul>
    </section>
    """
  end

  attr :id, :string, required: true
  attr :commands, :list, required: true

  defp commands(assigns) do
    assigns = assign(assigns, :rows, Enum.with_index(assigns.commands))

    ~H"""
    <ul id={@id} class="grid grid-cols-1 gap-2">
      <li :for={{{command, what}, i} <- @rows} class="grid grid-cols-1 gap-1">
        <span class="text-meta text-graphite">{what}</span>
        <.copy_line id={@id <> "-#{i}"} text={command} />
      </li>
    </ul>
    """
  end

  attr :id, :string, required: true
  attr :text, :string, required: true

  defp copy_line(assigns) do
    ~H"""
    <div class="flex items-center gap-2 rounded-md bg-well py-1 pr-1 pl-3">
      <code id={@id} class="min-w-0 flex-1 font-mono text-meta wrap-anywhere text-ink">{@text}</code>
      <.button
        id={@id <> "-copy"}
        type="button"
        intent={:tertiary}
        size="xs"
        data-copy={@text}
        aria-label={"Copy " <> @text}
        class="shrink-0"
      >
        <.icon name="hero-document-duplicate-micro" class="size-3.5" />
        <span data-copy-label>Copy</span>
      </.button>
    </div>
    """
  end

  defp links_only,
    do:
      {"bootstrap/install --links-only",
       "Relink skills and profiles from your #{Ontic.Compat.HostDefaults.registry()} folder"}

  defp doctor, do: {"bootstrap/doctor", "List what drifted on this machine"}

  defp codex_wiring(true, name),
    do: {"mcp-cutover #{name}", "Move it from a local command to mcpd for Codex"}

  defp codex_wiring(false, _name),
    do: {"codex-profile sync", "Wire mcpd's mounts into each Codex profile"}
end
