defmodule OnticWeb.Components.ThreadContextComponents do
  @moduledoc """
  Live Inspector `Context` tab rendered inside the 360 px Inspector drawer
  from `Ontic.Context.Snapshot` and `Ontic.Autonomy.effective/2`.

  On the phone it first shows the thread's autonomy pill and guard line,
  which the desk header carries and the phone header has no room for.

  Shows what carries across ephemeral session rotations: effective autonomy
  grants, latest session checkpoint, standing facts (with inline Confirm and
  Retract actions), open commitments and promises, active watched pull
  requests, standing watches and routines, live or blocked workers, and MCP
  health, anchored by a prominent "Fresh session (keep memory)" action.
  """
  use OnticWeb, :html

  import OnticWeb.ShellComponents, only: [badge: 1, lamp: 1]

  alias Ontic.{Autonomy, Paths, Stamp}
  alias Ontic.Agents.Presence
  alias Ontic.Fleet.Remote
  alias OnticWeb.Components.{Compactions, ContextFill}
  alias OnticWeb.SessionComponents

  @initial_fact_limit 10

  attr :snapshot, :map, default: nil
  attr :autonomy, :map, default: %{}
  attr :autonomy_pill, :any, default: nil, doc: "ThreadGuard.autonomy_pill/2, or nil"
  attr :guard, :map, default: nil
  attr :thread, :map, default: nil
  attr :session, :map, default: nil
  attr :live, :boolean, default: false
  attr :mcp, :map, default: nil
  attr :refreshing, :boolean, default: false

  attr :servers?, :boolean,
    default: nil,
    doc: "whether the MCP servers are drawn, when `session` does not say it"

  attr :fill, :map,
    default: nil,
    doc: "`Ontic.Sessions.Fill.read/1`, or nil from a machine that does not say it"

  attr :usage, :any, default: nil, doc: "the session or its usage"

  attr :compactions, :map,
    default: nil,
    doc: "`Ontic.Sessions.Compactions.shown/1`, or nil from a machine that does not say it"

  attr :compaction_href, :any, default: nil, doc: "a compaction's id to the path of its summary"
  attr :reveal, :any, default: nil, doc: "what `Compactions.list/1` brings into view"

  attr :linked, :string,
    default: nil,
    doc: "the machine that runs the thread, when not this one: links go there"

  attr :now, :any, required: true

  def inspector_context(assigns) do
    snapshot = assigns.snapshot
    eff = Autonomy.effective(assigns.autonomy, nil)
    grants = active_grants(eff)

    facts_all = (snapshot && snapshot.facts && snapshot.facts.all) || []
    facts_kept = (snapshot && snapshot.facts && snapshot.facts.kept_count) || length(facts_all)
    {facts_lead, facts_more} = Enum.split(facts_all, @initial_fact_limit)

    commitments = (snapshot && snapshot.commitments) || []
    pr_watches = (snapshot && snapshot.pr_watches) || []
    watches = (snapshot && snapshot.watches) || []
    workers = (snapshot && snapshot.workers) || []
    checkpoint = snapshot && snapshot.checkpoint

    empty? =
      is_nil(checkpoint) and facts_all == [] and commitments == [] and pr_watches == [] and
        watches == [] and workers == []

    can_rotate? =
      assigns.live or (assigns.session != nil and assigns.session.status != :ended)

    settings_link = settings_link(assigns.linked, assigns.thread)
    truth_href = project_truth_href(assigns.linked, assigns.thread)

    assigns =
      assign(assigns,
        eff: eff,
        grants: grants,
        facts_lead: facts_lead,
        facts_more: facts_more,
        facts_kept: facts_kept,
        commitments: commitments,
        pr_watches: pr_watches,
        watches: watches,
        workers: workers,
        checkpoint: checkpoint,
        harness: harness(assigns),
        empty?: empty?,
        can_rotate?: can_rotate?,
        settings_link: settings_link,
        truth_href: truth_href,
        wakes: OnticWeb.Wakes.title(assigns.guard)
      )

    ~H"""
    <div
      id="inspector-context"
      class="grid min-h-0 min-w-0 flex-1 grid-cols-1 content-start gap-5 overflow-y-auto px-4 pt-2 pb-safe-sheet"
    >
      <%!-- The desk header's status, read here on the phone. --%>
      <section
        :if={@autonomy_pill || @wakes}
        id="context-thread-status"
        class="grid min-w-0 grid-cols-1 gap-1 desk:hidden"
      >
        <h3 class="text-meta font-semibold text-graphite">This thread</h3>
        <p
          :if={@autonomy_pill}
          id="context-autonomy-pill"
          class="flex min-h-(--o-hit) min-w-0 items-center gap-2 text-body-sm text-ink"
        >
          <.icon
            name={if @autonomy_pill.run_free?, do: "hero-bolt-mini", else: "hero-shield-check-mini"}
            class="size-4 shrink-0 text-icon"
          />
          <span class="truncate">{@autonomy_pill.label}</span>
        </p>
        <button
          :if={@wakes}
          id="context-guard"
          type="button"
          phx-click="inspect_tab"
          phx-value-tab="ledger"
          class="flex min-h-(--o-hit) min-w-0 cursor-pointer items-center gap-2 rounded-md text-left text-body-sm text-ink hover:bg-hover"
        >
          <.icon name={Ontic.Icons.of(:wakes, :mini)} class="size-4 shrink-0 text-icon" />
          <span class="min-w-0 flex-1 truncate">{@wakes}</span>
          <.icon name="hero-chevron-right-mini" class="size-4 shrink-0 text-icon" />
        </button>
      </section>

      <%!-- Top rotation & session info bar --%>
      <section id="context-session-actions" class="grid min-w-0 grid-cols-1 gap-2">
        <div class="flex flex-wrap items-center gap-2">
          <.button
            :if={@can_rotate?}
            id="context-rotate-session"
            aria-label="Fresh session (keep memory)"
            type="button"
            size="sm"
            intent={:secondary}
            phx-click="rotate_session"
            phx-disable-with="Rotating"
          >
            <.icon name="hero-arrow-path-mini" class="size-4" /> Fresh session
          </.button>
          <.button
            :if={@thread && @thread.version}
            id="context-open-info"
            type="button"
            size="xs"
            intent={:tertiary}
            phx-click="info"
          >
            Session details
          </.button>
        </div>
        <p :if={@can_rotate?} class="text-caption text-graphite">
          Starts a clean session and keeps memory, watches and pull requests.
        </p>
      </section>

      <ContextFill.window :if={@fill} fill={@fill} harness={@harness} now={@now} />
      <ContextFill.total :if={@fill && @usage} usage={@usage} />
      <Compactions.list
        :if={@compactions}
        compactions={@compactions}
        href={@compaction_href}
        reveal={@reveal}
        now={@now}
      />

      <%!-- Effective external-write autonomy strip --%>
      <section
        id="context-autonomy"
        class="grid min-w-0 grid-cols-1 gap-2 border-t border-line pt-4"
      >
        <div class="flex items-center justify-between gap-2">
          <h3 class="text-meta font-semibold text-graphite">External writes</h3>
          <.button
            :if={@settings_link}
            id="context-autonomy-settings"
            size="xs"
            intent={:tertiary}
            navigate={@settings_link.href}
          >
            {@settings_link.label}
          </.button>
        </div>
        <%= if @grants == [] do %>
          <div id="context-autonomy-ask" class="grid min-w-0 grid-cols-1 gap-1">
            <.lamp kind="quiet" variant={:text}>Drafts only</.lamp>
            <p class="text-caption text-graphite">
              External writes and cross-domain actions wait for your approval as drafts.
            </p>
          </div>
        <% else %>
          <ul id="context-autonomy-grants" class="grid min-w-0 grid-cols-1 gap-1.5">
            <li
              :for={grant <- @grants}
              class="flex min-w-0 flex-wrap items-baseline justify-between gap-x-2 gap-y-0.5 text-meta"
            >
              <.lamp kind="live" variant={:text}>{grant.label}</.lamp>
              <span :if={grant.scope} class="truncate font-mono text-caption text-graphite">
                {grant.scope}
              </span>
            </li>
          </ul>
          <p class="text-caption text-graphite">Other external writes still come to you as drafts.</p>
        <% end %>
      </section>

      <%!-- Carries across sessions --%>
      <div
        :if={@snapshot}
        id="context-carries"
        class="grid min-w-0 grid-cols-1 gap-5 border-t border-line pt-4"
      >
        <div class="flex items-center justify-between gap-2">
          <h3 class="text-meta font-semibold text-ink">Carries across sessions</h3>
        </div>

        <.empty_state :if={@empty?} id="inspector-context-empty" icon="hero-bookmark-square">
          Nothing is saved to carry across sessions yet.
        </.empty_state>

        <%!-- 1. Latest Session Checkpoint --%>
        <section
          :if={@checkpoint}
          id="context-checkpoint"
          class="grid min-w-0 grid-cols-1 gap-2 rounded-lg border border-line bg-shelf px-3 py-2.5"
        >
          <div class="flex min-w-0 items-baseline justify-between gap-2">
            <h4 class="text-meta font-semibold text-graphite">Latest checkpoint</h4>
            <span class="shrink-0 text-caption text-graphite tabular-nums">
              {Stamp.stamp(@checkpoint.inserted_at, @now)}
            </span>
          </div>
          <p :if={@checkpoint.summary} class="text-body-sm text-ink break-words">
            <.context_text text={@checkpoint.summary} />
          </p>
          <div :if={(@checkpoint.open_loops || []) != []} class="grid min-w-0 grid-cols-1 gap-1">
            <p class="text-caption font-semibold text-graphite">Open loops</p>
            <ul class="grid min-w-0 grid-cols-1 gap-1 text-caption text-ink-2">
              <li :for={loop <- @checkpoint.open_loops} class="min-w-0 break-words">
                · <.context_text text={loop} />
              </li>
            </ul>
          </div>
          <div
            :if={(@checkpoint.watch_findings || []) != []}
            class="grid min-w-0 grid-cols-1 gap-1"
          >
            <p class="text-caption font-semibold text-graphite">Watch notes</p>
            <ul class="grid min-w-0 grid-cols-1 gap-1 text-caption text-ink-2">
              <li :for={finding <- @checkpoint.watch_findings} class="min-w-0 break-words">
                · <.context_text text={finding} />
              </li>
            </ul>
          </div>
        </section>

        <%!-- 2. Standing Facts (with quick inline Confirm / Retract) --%>
        <section
          :if={@facts_lead != []}
          id="context-facts"
          class="grid min-w-0 grid-cols-1 gap-2"
        >
          <div class="flex items-center justify-between gap-2">
            <h4 class="flex items-center gap-2 text-meta font-semibold text-graphite">
              Standing facts
              <.badge tone={:quiet}>{@facts_kept}</.badge>
            </h4>
            <.button
              :if={@truth_href}
              id="context-facts-all"
              size="xs"
              intent={:tertiary}
              navigate={@truth_href}
            >
              Open memory
            </.button>
          </div>
          <ul class="grid min-w-0 grid-cols-1 divide-y divide-line border-t border-line">
            <.context_fact_row :for={row <- @facts_lead} row={row} />
          </ul>
          <div :if={@facts_more != []} class="grid min-w-0 grid-cols-1 gap-1.5">
            <.disclosure_button
              id="context-facts-more-toggle"
              controls="context-facts-more"
              show={"Show #{length(@facts_more)} more"}
              hide="Show fewer"
              display="grid"
              class="-ml-2 justify-start"
            />
            <ul
              id="context-facts-more"
              class="hidden min-w-0 grid-cols-1 divide-y divide-line border-t border-line"
            >
              <.context_fact_row :for={row <- @facts_more} row={row} />
            </ul>
          </div>
        </section>

        <%!-- 3. Open Commitments & Promises --%>
        <section
          :if={@commitments != []}
          id="context-commitments"
          class="grid min-w-0 grid-cols-1 gap-2"
        >
          <h4 class="flex items-center gap-2 text-meta font-semibold text-graphite">
            Open commitments
            <.badge tone={:quiet}>{length(@commitments)}</.badge>
          </h4>
          <ul class="grid min-w-0 grid-cols-1 divide-y divide-line border-t border-line">
            <li
              :for={c <- @commitments}
              id={"context-commitment-" <> c.id}
              class="grid min-w-0 grid-cols-1 gap-1 py-2.5 text-meta"
            >
              <div class="flex min-w-0 items-start justify-between gap-2">
                <p class="min-w-0 flex-1 text-body-sm font-medium text-ink break-words">
                  <.context_text text={c.summary} />
                </p>
                <.lamp kind={commitment_lamp_kind(c.status)} variant={:text} class="shrink-0">
                  {commitment_status_label(c.status)}
                </.lamp>
              </div>
              <div class="flex min-w-0 flex-wrap items-center gap-x-2 gap-y-0.5 text-caption text-graphite tabular-nums">
                <span :if={c.ref} class="font-mono">{c.ref}</span>
                <span :if={c.due_at}>Due {Stamp.stamp(c.due_at, @now)}</span>
                <span
                  :if={c.next_action && c.next_action != ""}
                  class="min-w-0 break-words text-ink-2"
                >
                  <.context_text text={c.next_action} />
                </span>
              </div>
            </li>
          </ul>
        </section>

        <%!-- 4. Active Watched PRs --%>
        <section
          :if={@pr_watches != []}
          id="context-prs"
          class="grid min-w-0 grid-cols-1 gap-2"
        >
          <div class="flex items-center justify-between gap-2">
            <h4 class="flex items-center gap-2 text-meta font-semibold text-graphite">
              Watched pull requests
              <.badge tone={:quiet}>{length(@pr_watches)}</.badge>
            </h4>
            <.button id="context-prs-all" size="xs" intent={:tertiary} navigate="/prs">
              All PRs
            </.button>
          </div>
          <ul class="grid min-w-0 grid-cols-1 divide-y divide-line border-t border-line">
            <li
              :for={pr <- @pr_watches}
              id={"context-pr-" <> pr.id}
              class="grid min-w-0 grid-cols-1 gap-1 py-2.5 text-meta"
            >
              <div class="flex min-w-0 items-start justify-between gap-2">
                <a
                  href={"https://github.com/#{pr.repo_slug}/pull/#{pr.pr_number}"}
                  target="_blank"
                  rel="noopener noreferrer"
                  class="line-clamp-2 min-w-0 flex-1 text-body-sm font-semibold text-ink wrap-anywhere hover:underline"
                >
                  {pr.title || "#{pr.repo_slug} ##{pr.pr_number}"}
                </a>
                <.lamp kind={pr_lamp_kind(pr)} variant={:text} class="shrink-0">
                  {pr_status_label(pr)}
                </.lamp>
              </div>
              <div class="flex min-w-0 flex-wrap items-center justify-between gap-2 text-caption text-graphite">
                <span class="truncate font-mono">{pr.repo_slug} #{pr.pr_number}</span>
                <.button
                  id={"context-pr-open-" <> pr.id}
                  type="button"
                  size="xs"
                  intent={:tertiary}
                  phx-click="open_pr_details"
                  phx-value-id={pr.id}
                >
                  Details
                </.button>
              </div>
            </li>
          </ul>
        </section>

        <%!-- 5. Standing Watches & Routines --%>
        <section
          :if={@watches != []}
          id="context-watches"
          class="grid min-w-0 grid-cols-1 gap-2"
        >
          <h4 class="flex items-center gap-2 text-meta font-semibold text-graphite">
            Timers and routines
            <.badge tone={:quiet}>{length(@watches)}</.badge>
          </h4>
          <ul class="grid min-w-0 grid-cols-1 divide-y divide-line border-t border-line">
            <li
              :for={w <- @watches}
              id={"context-watch-" <> w.id}
              class="grid min-w-0 grid-cols-1 gap-1 py-2.5 text-meta"
            >
              <div class="flex min-w-0 items-start justify-between gap-2">
                <span class="min-w-0 flex-1 font-medium text-ink wrap-anywhere">{w.label}</span>
                <.lamp
                  kind={if(w.status == :paused, do: "turn", else: "live")}
                  variant={:text}
                  class="shrink-0"
                >
                  {if w.status == :paused, do: "Paused", else: "Active"}
                </.lamp>
              </div>
              <div class="flex min-w-0 flex-wrap items-center gap-x-2 gap-y-0.5 text-caption text-graphite tabular-nums">
                <span :if={w.cron} class="font-mono">{w.cron}</span>
                <span :if={w.next_run_at}>Next wake {Stamp.stamp(w.next_run_at, @now)}</span>
                <span :if={w.last_finding} class="text-ink-2">{w.last_finding}</span>
              </div>
            </li>
          </ul>
        </section>

        <%!-- 6. Live / Blocked Workers --%>
        <section
          :if={@workers != []}
          id="context-workers"
          class="grid min-w-0 grid-cols-1 gap-2"
        >
          <h4 class="flex items-center gap-2 text-meta font-semibold text-graphite">
            Workers
            <.badge tone={:quiet}>{length(@workers)}</.badge>
          </h4>
          <ul class="grid min-w-0 grid-cols-1 divide-y divide-line border-t border-line">
            <li
              :for={w <- @workers}
              id={"context-worker-" <> (w.ticket_ref || "worker")}
              class="grid min-w-0 grid-cols-1 gap-1 py-2.5 text-meta"
            >
              <div class="flex min-w-0 items-start justify-between gap-2">
                <.link
                  :if={w.ticket_ref}
                  navigate={
                    if(@linked,
                      do: Remote.thread_path(@linked, w.ticket_ref),
                      else: "/chat/" <> w.ticket_ref
                    )
                  }
                  class="line-clamp-2 min-w-0 flex-1 text-body-sm font-medium text-ink wrap-anywhere hover:underline"
                >
                  {w.title || w.ticket_ref}
                </.link>
                <span :if={!w.ticket_ref} class="min-w-0 flex-1 text-body-sm font-medium text-ink">
                  {w.title || "Worker"}
                </span>
                <.lamp kind={worker_lamp_kind(w.status)} variant={:text} class="shrink-0">
                  {worker_status_label(w.status)}
                </.lamp>
              </div>
              <div class="flex min-w-0 flex-wrap items-center gap-x-2 gap-y-0.5 text-caption text-graphite">
                <.harness_mark :if={w.harness} harness={w.harness} class="size-3.5" />
                <span :if={w.ticket_ref} class="font-mono">{w.ticket_ref}</span>
                <span :if={w.pr_number} class="font-mono">PR #{w.pr_number}</span>
              </div>
            </li>
          </ul>
        </section>
      </div>

      <%!-- 7. MCP Health --%>
      <section
        :if={
          if(@servers? == nil, do: @session && @live && @thread && @thread.version, else: @servers?)
        }
        id="context-mcp"
        class="grid min-w-0 grid-cols-1 gap-2 border-t border-line pt-4"
      >
        <h3 class="text-meta font-semibold text-graphite">MCP servers</h3>
        <SessionComponents.mcp_servers
          id="context-mcp-servers"
          status={@mcp}
          session_id={@session && @session.id}
          harness={@harness}
          refresh="refresh_mcp"
          refreshing={@refreshing}
          linked={@linked != nil}
        />
      </section>
    </div>
    """
  end

  defp harness(%{session: %{harness: harness}}), do: harness
  defp harness(%{thread: %{runs: %{harness: harness}}}), do: harness
  defp harness(%{thread: %{version: %{harness: harness}}}), do: harness
  defp harness(_none), do: nil

  attr :row, :map, required: true

  defp context_fact_row(assigns) do
    row = assigns.row
    confirmed? = row.review in [:confirmed, :corrected]
    predicate = String.replace(to_string(row.predicate || ""), "_", " ")
    value = row.object || row.value_text || ""

    assigns =
      assign(assigns,
        confirmed?: confirmed?,
        predicate: predicate,
        value: value
      )

    ~H"""
    <li
      id={"context-fact-" <> @row.id}
      data-fact-ref={@row.ref}
      class="grid min-w-0 grid-cols-1 gap-1.5 py-2.5 text-meta"
    >
      <div class="grid min-w-0 grid-cols-1 gap-0.5">
        <p class="min-w-0 text-body-sm text-ink break-words">
          <.context_token text={@row.subject} class="font-semibold" />
          <span class="text-ink-2">{@predicate}</span>
          <.context_token text={@value} />
        </p>
        <div class="flex min-w-0 flex-wrap items-center gap-x-2 gap-y-0.5 text-caption text-graphite">
          <%= cond do %>
            <% @confirmed? -> %>
              <.lamp kind="done" variant={:text}>Confirmed</.lamp>
            <% @row.agent_changed -> %>
              <.lamp kind="turn" variant={:text}>Changed</.lamp>
            <% true -> %>
              <.lamp kind="quiet" variant={:text}>Unreviewed</.lamp>
          <% end %>
          <span class="font-mono">{@row.ref}</span>
        </div>
      </div>
      <div class="-ml-2 flex flex-wrap items-center gap-1">
        <.button
          :if={!@confirmed?}
          id={"context-fact-confirm-" <> @row.id}
          type="button"
          size="xs"
          intent={:tertiary}
          phx-click="confirm_context_fact"
          phx-value-id={@row.id}
        >
          Confirm
        </.button>
        <.button
          id={"context-fact-retract-" <> @row.id}
          type="button"
          size="xs"
          intent={:tertiary}
          phx-click="retract_context_fact"
          phx-value-id={@row.id}
        >
          Retract
        </.button>
      </div>
    </li>
    """
  end

  ## Pure formatting helpers

  @path_token_re ~r"(?:[~]/|/|(?:[A-Za-z0-9._-]+/){2,})[A-Za-z0-9._:/@~+-]+"

  attr :text, :string, default: ""
  attr :class, :any, default: nil

  defp context_token(assigns) do
    text = to_string(assigns.text || "")
    assigns = assign(assigns, text: text, path?: pure_path?(text))

    ~H"""
    <%= if @path? do %>
      <.context_path path={@text} class={@class} />
    <% else %>
      <span class={@class}><.context_text text={@text} /></span>
    <% end %>
    """
  end

  attr :text, :string, default: ""

  defp context_text(assigns) do
    segments = split_context_paths(to_string(assigns.text || ""))
    assigns = assign(assigns, segments: segments)

    ~H"""
    <%= for seg <- @segments do %>
      <%= case seg do %>
        <% {:path, path} -> %>
          <.context_path path={path} />
        <% {:text, chunk} -> %>
          {chunk}
      <% end %>
    <% end %>
    """
  end

  attr :path, :string, required: true
  attr :class, :any, default: nil

  defp context_path(assigns) do
    condensed = Paths.condense(assigns.path)
    parts = String.split(condensed, ~r{(?<=/)}, trim: true)
    assigns = assign(assigns, parts: parts, condensed: condensed)

    ~H"""
    <code
      data-context-path
      title={@path}
      class={[
        "inline-block max-w-full align-bottom font-mono text-caption text-ink-2",
        if(length(@parts) <= 1, do: "truncate", else: "break-normal"),
        @class
      ]}
      phx-no-format
    ><%= for part <- @parts do %>{part}<wbr /><% end %></code>
    """
  end

  defp pure_path?(text) do
    trimmed = String.trim(text)

    trimmed != "" and not String.contains?(trimmed, [" ", "\n", "\t"]) and
      (String.starts_with?(trimmed, "/") or match?(<<?~, ?/, _::binary>>, trimmed) or
         length(String.split(trimmed, "/")) >= 3)
  end

  defp split_context_paths(text) do
    if String.contains?(text, "/") do
      Regex.split(@path_token_re, text, include_captures: true, trim: true)
      |> Enum.map(fn chunk ->
        if Regex.match?(@path_token_re, chunk) and String.length(chunk) > 20 do
          {:path, chunk}
        else
          {:text, chunk}
        end
      end)
    else
      [{:text, text}]
    end
  end

  defp active_grants(eff) do
    slack_scope = scope_label(eff["slack_channels"])
    jira_scope = scope_label(eff["jira_projects"])

    [
      eff["slack_reply"] && %{label: "Slack replies", scope: slack_scope},
      eff["slack_post"] && %{label: "Slack posts", scope: slack_scope},
      eff["slack_react_mark"] && %{label: "Slack reactions", scope: slack_scope},
      eff["jira_comment"] && %{label: "Jira comments", scope: jira_scope},
      eff["jira_transition"] && %{label: "Jira transitions", scope: jira_scope},
      eff["jira_edit"] && %{label: "Jira edits", scope: jira_scope},
      eff["cross_domain"] && %{label: "Cross-domain", scope: nil},
      eff["routines_auto"] && %{label: "Auto routines", scope: nil},
      eff["outside_agents"] && %{label: "Outside agent CLIs", scope: nil}
    ]
    |> Enum.filter(&is_map/1)
  end

  defp scope_label([]), do: nil
  defp scope_label(list) when is_list(list), do: Enum.join(list, ", ")
  defp scope_label(_), do: nil

  # What a linked thread's agent may do stands on its own machine, also where this one has the
  # project too.
  defp settings_link(instance, %{project: %{slug: "" <> _ = slug}}) do
    href = if instance, do: Remote.project_path(instance, slug), else: "/projects/#{slug}"
    %{label: "Project settings", href: href}
  end

  defp settings_link(nil, %{agent: %{slug: slug}})
       when is_binary(slug) and slug != "plain",
       do: %{label: "Agent settings", href: "/agents/#{slug}"}

  defp settings_link(instance, %{agent_slug: "" <> _ = slug}) when is_binary(instance),
    do: %{label: "Agent settings", href: Remote.agent_path(instance, slug)}

  defp settings_link(_instance, _thread), do: nil

  # The page of a linked machine's project lists its facts on the Overview.
  defp project_truth_href(nil, %{project: %{slug: slug}}) when is_binary(slug),
    do: "/projects/#{slug}?tab=truth"

  defp project_truth_href(instance, %{project: %{slug: "" <> _ = slug}}),
    do: Remote.project_path(instance, slug)

  defp project_truth_href(_instance, _thread), do: nil

  defp commitment_lamp_kind(:failed), do: "stuck"
  defp commitment_lamp_kind(:blocked), do: "turn"
  defp commitment_lamp_kind(:open), do: "live"
  defp commitment_lamp_kind(_), do: "quiet"

  defp commitment_status_label(:failed), do: "Failed"
  defp commitment_status_label(:blocked), do: "Blocked"
  defp commitment_status_label(:pending_undo), do: "Starting soon"
  defp commitment_status_label(:open), do: "Open"
  defp commitment_status_label(_), do: "Open"

  defp pr_lamp_kind(%{mergeable: :conflicting}), do: "stuck"
  defp pr_lamp_kind(%{checks_state: :failure}), do: "stuck"
  defp pr_lamp_kind(%{review_state: :changes_requested}), do: "turn"
  defp pr_lamp_kind(%{checks_state: :success, review_state: :approved}), do: "live"
  defp pr_lamp_kind(_), do: "quiet"

  defp pr_status_label(%{mergeable: :conflicting}), do: "Merge conflict"
  defp pr_status_label(%{checks_state: :failure}), do: "Checks failing"
  defp pr_status_label(%{review_state: :changes_requested}), do: "Changes requested"
  defp pr_status_label(%{checks_state: :success, review_state: :approved}), do: "Approved"
  defp pr_status_label(%{checks_state: :pending}), do: "Checks running"
  defp pr_status_label(%{checks_state: :success}), do: "Checks passing"
  defp pr_status_label(_), do: "Watching"

  defp worker_lamp_kind(status) when status in [:failed, :crashed, :hung, :error, :login_expired],
    do: "stuck"

  defp worker_lamp_kind(:waiting), do: "turn"
  defp worker_lamp_kind(:quota), do: "turn"
  defp worker_lamp_kind(status) when status in [:running, :starting], do: "live"
  defp worker_lamp_kind(_), do: "quiet"

  defp worker_status_label(:running), do: Presence.word(:working)
  defp worker_status_label(:starting), do: "Starting"
  defp worker_status_label(:waiting), do: Presence.word(:waiting)
  defp worker_status_label(:queued), do: "Queued"
  defp worker_status_label(:idle), do: Presence.word(:idle)
  defp worker_status_label(:quota), do: "Quota held"
  defp worker_status_label(_), do: Presence.word(:stuck)
end
