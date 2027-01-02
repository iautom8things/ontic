defmodule OnticWeb.SessionComponents do
  @moduledoc """
  The parts of the session pages (ontic.web.threads): the /sessions row,
  which reads as a table row on a desktop-width page and as a card on a
  phone-width one, the session record, the reader's turns with their tool
  rows, and the words both pages use for a session: its title, when it ran,
  why it ended, what followed it and its usage.

  Components render what they are given. They read no storage and write
  nothing: the reader's conversation comes from the harness module's
  `history/1` through `OnticWeb.SessionLive`.
  """
  use OnticWeb, :html

  import OnticWeb.ShellComponents, only: [lamp: 1]

  alias Ontic.Agents.Icon
  alias Ontic.Harness
  alias Ontic.Ontology.Source
  alias Ontic.Sessions.{Fill, Session}
  alias Ontic.Stamp
  alias Ontic.Threads.Asked
  alias Ontic.Tokens
  alias OnticWeb.Components.ContextFill
  alias OnticWeb.{Glyphs, ThreadComponents}

  @reasons [
    finished: {"done", "Finished"},
    ended_by_owner: {"quiet", "Ended by you"},
    idle: {"quiet", Ontic.Agents.Presence.word(:idle)},
    crashed: {"stuck", "Crashed"},
    hung: {"stuck", "Hung"},
    host_restarted: {"quiet", "Host restarted"},
    quota: {"quiet", "Quota"},
    login_expired: {"stuck", "Login expired"},
    restarted: {"quiet", "Restarted"},
    harness_switched: {"quiet", "Harness switched"},
    error: {"stuck", "Error"}
  ]

  ## Words

  @doc "Every end reason with its words, in the order the filter lists them."
  @spec reasons() :: [{atom(), String.t()}]
  def reasons, do: for({reason, {_kind, label}} <- @reasons, do: {reason, label})

  @doc """
  Why a session ended, as a lamp kind and words: Live while it runs, else
  its end reason, such as {"stuck", "Crashed"}.
  """
  @spec why(Session.t()) :: {String.t(), String.t()}
  def why(%Session{status: status}) when status != :ended, do: {"live", "Live"}
  def why(%Session{end_reason: reason}), do: Keyword.get(@reasons, reason, {"quiet", "Ended"})

  @doc """
  What followed an ended session, from the next session's record: "Resumed"
  when the next one picked this conversation up where it stopped, "Handed
  off" when a new one started with this session's handoff, else nil.
  """
  @spec recovery(Session.t(), Session.t() | nil) :: String.t() | nil
  def recovery(%Session{id: id} = session, %Session{} = next) do
    cond do
      Session.resumed?(session, next) -> "Resumed"
      next.handoff_from_id == id -> "Handed off"
      true -> nil
    end
  end

  def recovery(_session, _next), do: nil

  @doc """
  The reader's title and crumb, its harness and start through
  `Ontic.Stamp`: "Claude, 6:41 AM" today, "Claude, Thu 6:41 AM" this week.
  """
  @spec title(Session.t(), DateTime.t()) :: String.t()
  def title(%Session{} = s, now \\ DateTime.utc_now()),
    do: "#{harness_text(s.harness)}, #{Stamp.stamp(started(s), now)}"

  @doc ~s(When a session ran: "Thu 6:41 to 7:58 AM", or "Since Thu 9:00 AM" while it runs.)
  @spec ran(Session.t(), DateTime.t()) :: String.t()
  def ran(%Session{status: status} = s, now) when status != :ended,
    do: "Since " <> Stamp.stamp(started(s), now)

  def ran(%Session{} = s, now), do: Stamp.range(started(s), s.ended_at, now)

  defp started(%Session{started_at: nil, inserted_at: at}), do: at
  defp started(%Session{started_at: at}), do: at

  @doc """
  A session's tokens: "412k in, 38k out", counting cached input as input.
  With none, a live session reads "No usage yet" and an ended one "No usage
  reported".
  """
  @spec usage(Session.t() | map() | nil) :: String.t()
  def usage(%Session{status: :ended, usage: usage}) when usage == %{} or is_nil(usage),
    do: "No usage reported"

  def usage(%Session{usage: usage}), do: usage(usage)
  def usage(usage) when usage == %{} or is_nil(usage), do: "No usage yet"

  def usage(usage) do
    input = Enum.sum(for key <- ~w(input cache_read cache_write), do: num(usage[key]))
    "#{Tokens.short(input)} in, #{Tokens.short(num(usage["output"]))} out"
  end

  @doc ~s(What a session's tokens cost at API prices, such as "$1.24 API price", or nil when the harness gave none.)
  @spec cost(map() | nil) :: String.t() | nil
  def cost(%{"cost_usd" => cost}) when is_number(cost) and cost > 0,
    do: "$" <> :erlang.float_to_binary(cost / 1, decimals: 2) <> " API price"

  def cost(_usage), do: nil

  @doc ~s(One usage count in short form, such as "412k", "0" when none was reported.)
  @spec token_count(term()) :: String.t()
  def token_count(n), do: Tokens.short(num(n))

  defp num(n) when is_number(n), do: n
  defp num(_other), do: 0

  @doc """
  The name a session goes by: a worker's ticket title (`title`, its ref
  when the title is unknown), a helper's title or model label ("Gemini 4 Neon xhigh"),
  else its agent's name.
  """
  @spec who(Session.t(), map() | nil, String.t() | nil) :: String.t()
  def who(%Session{kind: :worker, ticket_ref: ref}, _agent, title) when is_binary(ref),
    do: title || ref

  def who(%Session{kind: :helper} = session, _agent, _title),
    do: session.title || Ontic.Helpers.label(session)

  def who(_session, %{name: name}, _title), do: name
  def who(_session, nil, _title), do: "Unknown agent"

  @doc """
  The ref a worker session shows muted after its ticket title, nil when
  it has no title, so the ref is already its name.
  """
  @spec ref(Session.t(), String.t() | nil) :: String.t() | nil
  def ref(%Session{kind: :worker, ticket_ref: ref}, title)
      when is_binary(ref) and is_binary(title),
      do: ref

  def ref(_session, _title), do: nil

  @doc ~s(The agent version a session ran: "Version 7", or "Worker v2" for a template.)
  @spec definition(map() | nil, integer() | nil) :: String.t()
  def definition(%{kind: :chat}, n) when is_integer(n), do: "Version #{n}"
  def definition(%{name: name}, n) when is_integer(n), do: "#{name} v#{n}"
  def definition(_agent, _n), do: "Version unknown"

  @doc """
  The thread a session belongs to: /chat/<thread id> for a project
  thread's, /chat/<slug> for a chat agent's own chat,
  /chat/<ticket> for a worker, /chat/<id> for a helper, nil for an
  extractor or eval session.
  """
  @spec thread_path(Session.t(), map() | nil) :: String.t() | nil
  def thread_path(%Session{kind: :chat, thread_id: id}, _agent) when is_binary(id),
    do: "/chat/" <> id

  def thread_path(%Session{kind: :chat}, %{slug: slug}), do: "/chat/" <> slug

  def thread_path(%Session{kind: :worker, ticket_ref: ref}, _agent) when is_binary(ref),
    do: "/chat/" <> ref

  def thread_path(%Session{kind: :helper, id: id}, _agent) when is_binary(id),
    do: Ontic.Helpers.thread_path(id)

  def thread_path(_session, _agent), do: nil

  @doc """
  Where Open on a `harness_turn` source goes: that turn's anchor in the
  session reader, /sessions/<id>#t-<seq>. nil for any other source.
  """
  @spec turn_href(Source.t() | map()) :: String.t() | nil
  # A turn on a linked machine has no page here (Ontic.Ontology.Sync).
  def turn_href(%Source{locator: %{"machine" => _name}}), do: nil

  def turn_href(%Source{kind: :harness_turn, locator: %{"session_id" => id, "turn" => turn}}),
    do: "/sessions/#{id}#t-#{turn}"

  def turn_href(_source), do: nil

  @doc "The path a session's pointer names in the harness's storage, or nil."
  @spec stored_at(map() | nil) :: String.t() | nil
  def stored_at(%{"store" => store}) when is_binary(store), do: store
  def stored_at(%{"home" => home, "id" => id}) when is_binary(home), do: "#{home}, session #{id}"
  def stored_at(_pointer), do: nil

  ## The list

  @doc """
  A session on /sessions, `#session-row-<id>`, linking to its reader. On a
  desktop-width page it is a table row (agent, runs on, when, why it ended,
  usage); on a phone-width page it is a card.
  """
  attr :id, :string, required: true

  attr :row, :map,
    required: true,
    doc:
      "session, agent, version (n), pick, title and next, and of a linked machine's its instance, path and after"

  attr :now, :any, required: true

  def session_row(assigns) do
    s = assigns.row.session
    {kind, label} = why(s)

    assigns =
      assign(assigns,
        s: s,
        who: who(s, assigns.row.agent, assigns.row[:title]),
        ref: ref(s, assigns.row[:title]),
        mark: Icon.mark_for(assigns.row.pick || assigns.row.agent || s),
        definition:
          (assigns.row[:parent] && "Helper of #{assigns.row.parent.name}") ||
            definition(assigns.row.agent, assigns.row.version),
        lamp_kind: kind,
        lamp_label: label,
        follow: assigns.row[:after] || recovery(s, assigns.row.next),
        ran: ran(s, assigns.now),
        instance: assigns.row[:instance]
      )

    ~H"""
    <.link
      navigate={@row[:path] || "/sessions/" <> @s.id}
      id={@id}
      class="group block rounded-xl border border-line bg-raised px-3.5 py-3 shadow-hairline transition-colors duration-(--o-dur-fast) hover:bg-hover desk:grid desk:grid-cols-12 desk:items-center desk:gap-4 desk:rounded-none desk:border-0 desk:border-t desk:px-4 desk:py-2.5 desk:shadow-none desk:first:border-t-0"
    >
      <%!-- Desktop: the table row's cells --%>
      <span class="hidden min-w-0 overflow-hidden items-center gap-3 desk:col-span-3 desk:flex">
        <.agent_mark mark={@mark} size={32} />
        <span class="min-w-0 flex-1 overflow-hidden">
          <span class="flex min-w-0 items-baseline gap-1.5 overflow-hidden">
            <b class="min-w-0 truncate text-body-sm font-semibold">{@who}</b>
            <.session_ref :if={@ref} ref={@ref} />
          </span>
          <span class="flex min-w-0 items-center gap-1.5 text-meta text-graphite">
            <.instance_tag :if={@instance} name={@instance} variant={:pill} class="shrink-0" />
            <span :if={!@instance or @row[:parent]} class="truncate">{@definition}</span>
          </span>
        </span>
      </span>
      <span class="hidden min-w-0 desk:col-span-3 desk:block">
        <.harness_name harness={@s.harness} class="text-body-sm" />
        <span class="flex min-w-0 items-center gap-1.5 text-meta text-graphite">
          <span class="truncate">
            {if @s.kind == :helper && @s.title, do: Ontic.Helpers.label(@s), else: @s.model}
          </span>
          <.profile_tag :if={@s.profile} profile={@s.profile} domain={@s.domain} />
        </span>
      </span>
      <span class="hidden text-body-sm tabular-nums desk:col-span-2 desk:block">
        {String.replace_prefix(@ran, "Since ", "")}
      </span>
      <span class="hidden min-w-0 flex-col items-start gap-1 desk:col-span-2 desk:flex">
        <.lamp kind={@lamp_kind}>{@lamp_label}</.lamp>
        <.follow :if={@follow} text={@follow} />
      </span>
      <span class="hidden items-center justify-end gap-3 text-body-sm tabular-nums desk:col-span-2 desk:flex">
        {usage(@s)}
        <.icon
          name="hero-chevron-right-mini"
          class="size-4 shrink-0 text-icon transition-transform duration-(--o-dur-fast) group-hover:translate-x-0.5"
        />
      </span>

      <%!-- Phone: the card --%>
      <span class="flex items-start gap-3 desk:hidden">
        <.agent_mark mark={@mark} size={32} />
        <span class="flex min-w-0 flex-1 flex-col gap-1">
          <span class="flex items-baseline justify-between gap-2">
            <span class="flex min-w-0 items-baseline gap-1.5 overflow-hidden">
              <b class="min-w-0 truncate text-body font-semibold">{@who}</b>
              <.session_ref :if={@ref} ref={@ref} />
            </span>
            <%!-- A span on 12 hours is wide, so it is set small and the name keeps its letters. --%>
            <span class={[
              "shrink-0 text-graphite tabular-nums",
              if(@s.status == :ended, do: "text-caption", else: "text-meta")
            ]}>
              {@ran}
            </span>
          </span>
          <span :if={@row[:parent]} class="truncate text-meta text-graphite">{@definition}</span>
          <.runs_on {runs(@s)} class="truncate text-meta text-ink-2" />
          <.instance_tag
            :if={@instance}
            name={@instance}
            variant={:pill}
            class="justify-self-start self-start"
          />
          <span class="mt-1 flex flex-wrap items-center gap-x-2.5 gap-y-1.5">
            <.lamp kind={@lamp_kind}>{@lamp_label}</.lamp>
            <.follow :if={@follow} text={@follow} />
            <span class="ml-auto text-meta text-graphite tabular-nums">{usage(@s)}</span>
          </span>
        </span>
      </span>
    </.link>
    """
  end

  attr :ref, :string, required: true

  # A worker's ref, muted after its title: ids go last.
  defp session_ref(assigns) do
    ~H"""
    <span class="min-w-0 max-w-full truncate font-mono text-caption text-graphite">{@ref}</span>
    """
  end

  attr :text, :string, required: true
  attr :href, :string, default: nil
  attr :id, :string, default: nil

  defp follow(assigns) do
    ~H"""
    <%= if @href do %>
      <.button navigate={@href} id={@id} intent={:tertiary} size="xs">
        <.icon name={follow_icon(@text)} class="size-3.5 text-icon" />{@text}
      </.button>
    <% else %>
      <span id={@id} class="inline-flex items-center gap-1.5 text-meta text-ink-2">
        <.icon name={follow_icon(@text)} class="size-3.5 text-icon" />{@text}
      </span>
    <% end %>
    """
  end

  defp follow_icon("Resumed"), do: "hero-link-micro"
  defp follow_icon(_text), do: "hero-arrow-path-micro"

  ## The record

  @doc """
  The session's details, `#session-record`: agent, harness, its status
  while it is live or why it ended with what followed, usage, then the agent version (linking to it on the
  agent page), model, effort, profile with its domain, started, ended and
  started by.
  While the session is live, `mcp` adds its MCP servers with Refresh servers
  (`mcp_servers/1`) and `catalog` the skills it pins (`skills/1`) after
  usage. On a phone-width page the rows after
  usage fold behind "Version, model, effort, profile and times".
  """
  attr :session, :map, required: true
  attr :agent, :map, default: nil
  attr :mark, :any, required: true, doc: "what Ontic.Agents.Icon.mark_for/1 gives who ran it"

  attr :title, :string,
    required: true,
    doc: "a worker's ticket title, nil for a chat session or a worker with no row"

  attr :version, :integer, default: nil
  attr :next, :map, default: nil
  attr :started_by, :string, required: true
  attr :now, :any, required: true
  attr :live, :boolean, default: false, doc: "whether the session runs now"
  attr :mcp, :map, default: nil
  attr :catalog, :map, default: nil
  attr :refreshing, :boolean, default: false

  def record(assigns) do
    s = assigns.session
    {kind, label} = why(s)

    assigns =
      assign(assigns,
        s: s,
        who: who(s, assigns.agent, assigns.title),
        ref: ref(s, assigns.title),
        href: agent_href(s, assigns.agent),
        lamp_kind: kind,
        lamp_label: label,
        follow: recovery(s, assigns.next)
      )

    ~H"""
    <aside
      id="session-record"
      aria-labelledby="session-record-h"
      class="rounded-xl border border-line bg-raised px-5 pt-4.5 pb-5 shadow-hairline"
    >
      <h2 id="session-record-h" class="mb-3 text-body font-semibold tracking-snug">
        Session details
      </h2>
      <dl class="grid grid-cols-3 gap-x-3 gap-y-2.5 text-body-sm">
        <.kv label="Agent" id="record-agent">
          <span class="flex items-start gap-2">
            <.agent_mark mark={@mark} size={20} />
            <span class="min-w-0">
              <.link
                :if={@href}
                id="record-agent-link"
                navigate={@href}
                class="relative font-medium hover:underline max-desk:after:absolute max-desk:after:inset-x-0 max-desk:after:top-1/2 max-desk:after:h-(--o-hit) max-desk:after:-translate-y-1/2"
              >
                {@who}
              </.link>
              <span :if={!@href}>{@who}</span>
              <.session_ref :if={@ref} ref={@ref} />
            </span>
          </span>
        </.kv>
        <.kv label="Harness" id="record-harness"><.harness_name harness={@s.harness} /></.kv>
        <.kv label={if @s.status == :ended, do: "Why it ended", else: "Status"} id="record-why">
          <span class="flex flex-col items-start gap-1.5">
            <.lamp kind={@lamp_kind}>{@lamp_label}</.lamp>
            <.follow
              :if={@follow}
              id="record-recovery"
              text={@follow}
              href={"/sessions/" <> @next.id}
            />
          </span>
        </.kv>
        <.kv label="Context" id="record-context">
          <span class="tabular-nums">{ContextFill.line(Fill.read(@s))}</span>
        </.kv>
        <.kv label="Session total" id="record-usage">
          {usage(@s)}<span :if={cost(@s.usage)} class="text-graphite">, {cost(@s.usage)}</span>
        </.kv>
        <.kv :if={@live} label="MCP servers" id="record-mcp">
          <.mcp_servers
            id="record-mcp-list"
            status={@mcp}
            session_id={@s.id}
            harness={@s.harness}
            refresh="refresh_mcp"
            refreshing={@refreshing}
          />
        </.kv>
        <.kv :if={@live && @catalog} label="Skills" id="record-skills">
          <.skills
            id="record-skills-list"
            pins={for(entry <- @catalog.commands, entry.pinned?, do: entry.name)}
            missing={@catalog.missing_pinned_skills}
          />
        </.kv>
      </dl>

      <button
        type="button"
        id="record-more-toggle"
        phx-click={
          JS.toggle_class("max-desk:hidden", to: "#record-more")
          |> JS.toggle_class("rotate-90", to: "#record-more-toggle .hero-chevron-right-mini")
        }
        class="mt-3 flex min-h-(--o-hit) w-full items-center gap-1.5 text-meta font-semibold text-graphite desk:hidden"
      >
        <.icon
          name="hero-chevron-right-mini"
          class="size-4 transition-transform duration-(--o-dur-quick)"
        /> Version, model, effort, profile and times
      </button>

      <div id="record-more" class="max-desk:hidden">
        <dl class="mt-2.5 grid grid-cols-3 gap-x-3 gap-y-2.5 text-body-sm">
          <.kv label="Version" id="record-definition">
            <%= if @agent && @version do %>
              <.link
                navigate={"/agents/#{@agent.slug}#version-#{@version}"}
                id="record-version"
                class="font-medium underline underline-offset-2 hover:text-ink-2"
              >
                v{@version}
              </.link>
            <% else %>
              Unknown
            <% end %>
          </.kv>
          <.kv label="Model" id="record-model">{@s.model}</.kv>
          <.kv label="Effort" id="record-effort">{Ontic.Harness.Models.effort_label(@s.effort)}</.kv>
          <.kv label="Profile" id="record-profile">
            <span class="inline-flex flex-wrap items-center gap-1.5">
              <.profile_tag profile={@s.profile} domain={@s.domain} />
              <.domain_tag :if={@s.domain} domain={@s.domain} />
            </span>
          </.kv>
          <.kv label="Started" id="record-started">
            {if @s.started_at, do: Stamp.stamp(@s.started_at, @now), else: "Not yet"}
          </.kv>
          <.kv label="Ended" id="record-ended">
            {cond do
              @s.status != :ended -> "Not yet"
              @s.ended_at -> Stamp.stamp(@s.ended_at, @now)
              true -> "Unknown"
            end}
          </.kv>
          <.kv label="Started by" id="record-started-by">{@started_by}</.kv>
        </dl>
      </div>
    </aside>
    """
  end

  attr :label, :string, required: true
  attr :id, :string, required: true
  slot :inner_block, required: true

  defp kv(assigns) do
    ~H"""
    <dt class="text-graphite">{@label}</dt>
    <dd id={@id} class="col-span-2 min-w-0 text-ink">{render_slot(@inner_block)}</dd>
    """
  end

  # Where the record's Agent row goes: a worker session to its worker's
  # thread, never the Worker template's page; a chat session to its agent.
  defp agent_href(%Session{kind: :worker, ticket_ref: ref}, _agent) when is_binary(ref),
    do: "/chat/" <> ref

  defp agent_href(_session, %{slug: slug}), do: "/agents/" <> slug
  defp agent_href(_session, nil), do: nil

  ## MCP servers and skills

  @doc """
  A live session's MCP servers (ontic.web.threads.req.session_mcp), from
  the report its harness last gave (`Ontic.Runtime.Gate.Rows.mcp_status/1`):
  each server's name with a text lamp, Connected (live) with its tool
  count, Needs sign-in (turn, since it waits on the owner), Failed (stuck)
  with its error and Diagnose, and quiet for a server the harness only
  lists as configured, one still starting or turned off, and one the
  agent does not mount, whose tools the gate denies. `refresh` is the
  event Refresh sends, nil for none; it reads Refreshing while `refreshing`.
  """
  attr :id, :string, required: true

  attr :status, :map,
    default: nil,
    doc: "%{servers, updated_at} with an optional error and refresh"

  attr :session_id, :string, default: nil
  attr :harness, :atom, default: nil
  attr :refresh, :string, default: nil
  attr :refreshing, :boolean, default: false

  attr :linked, :boolean,
    default: false,
    doc: "another machine's session, which nobody here can diagnose"

  def mcp_servers(assigns) do
    assigns = assign(assigns, :servers, (assigns.status && assigns.status[:servers]) || [])

    ~H"""
    <div id={@id} class="grid min-w-0 gap-1.5">
      <p :if={@status == nil} id={@id <> "-none"} class="text-graphite">
        {if @harness, do: harness_text(@harness), else: "The harness"} has not reported its servers yet.
      </p>
      <p :if={@status && @servers == []} id={@id <> "-none"} class="text-graphite">
        No MCP servers on this session.
      </p>
      <ul :if={@servers != []} class="grid min-w-0 gap-1.5">
        <li :for={server <- @servers} id={mcp_id(@id, server)} class="grid min-w-0 gap-1">
          <span class="flex min-w-0 flex-wrap items-baseline gap-x-2 gap-y-0.5">
            <span class="min-w-0 font-mono text-ink wrap-anywhere">{server.name}</span>
            <.lamp kind={mcp_kind(server)} variant={:text}>{mcp_word(server)}</.lamp>
            <span :if={mcp_tools(server)} class="text-graphite">{mcp_tools(server)}</span>
            <span :if={server[:own?]} class="text-graphite">yours</span>
          </span>
          <span
            :if={mcp_kind(server) == "stuck"}
            class="flex min-w-0 flex-wrap items-center gap-x-2 gap-y-1"
          >
            <span :if={server[:error]} class="min-w-0 text-stuck-ink wrap-anywhere">
              {server.error}
            </span>
            <.diagnose
              :if={!@linked}
              id={mcp_id(@id, server) <> "-diagnose"}
              failure={mcp_failure(server, @session_id, @status)}
            />
          </span>
        </li>
      </ul>
      <p :if={@status && @status[:desktop?]} id={@id <> "-desktop"} class="text-graphite">
        cua-driver is on this Mac but not loaded as a tool here. The agent uses its command line for desktop apps.
      </p>
      <p :if={@status && @status[:error]} id={@id <> "-error"} class="text-graphite">
        {@status.error} The list shows its last report.
      </p>
      <p :if={@status && @status[:refresh] == :timed_out} id={@id <> "-late"} class="text-graphite">
        The refresh got no answer, so the list shows the last report.
      </p>
      <div :if={@refresh} class="mt-1.5">
        <.button
          id={@id <> "-refresh"}
          type="button"
          intent={:tertiary}
          size="sm"
          phx-click={@refresh}
          disabled={@refreshing}
          class="-ml-3"
        >
          <.icon name="hero-arrow-path-mini" class="size-4" />
          {if @refreshing, do: "Refreshing", else: "Refresh servers"}
        </.button>
      </div>
    </div>
    """
  end

  # A server's name as a DOM id part: a claude.ai connector's name holds
  # spaces and dots.
  defp mcp_id(id, server), do: id <> "-" <> String.replace(server.name, ~r/[^A-Za-z0-9_-]+/, "-")

  @doc "The lamp kind of an MCP server's status: live, turn, stuck or quiet."
  @spec mcp_kind(map()) :: String.t()
  def mcp_kind(%{foreign?: true}), do: "quiet"
  def mcp_kind(%{status: :connected}), do: "live"
  def mcp_kind(%{status: :needs_auth}), do: "turn"
  def mcp_kind(%{status: :failed}), do: "stuck"
  def mcp_kind(_server), do: "quiet"

  defp mcp_word(%{foreign?: true}), do: "Off for this agent"
  defp mcp_word(%{status: :connected}), do: "Connected"
  defp mcp_word(%{status: :needs_auth}), do: "Needs sign-in"
  defp mcp_word(%{status: :failed}), do: "Failed"
  defp mcp_word(%{status: :configured}), do: "Configured"
  defp mcp_word(%{status: :disabled}), do: "Turned off"
  defp mcp_word(_server), do: "Starting"

  # A server off for this agent offers it no tools, whatever it reports.
  defp mcp_tools(%{foreign?: true}), do: nil
  defp mcp_tools(%{status: :connected, tools: 1}), do: "1 tool"
  defp mcp_tools(%{status: :connected, tools: n}) when is_integer(n), do: "#{n} tools"
  defp mcp_tools(_server), do: nil

  defp mcp_failure(server, session_id, status) do
    %{
      what: "The #{server.name} MCP server failed on a live session",
      error: server[:error] || "#{server.name} reported failed with no error.",
      at: status[:updated_at],
      records: [{"session", session_id}],
      modules: ["Ontic.Runtime.Session", "Ontic.Runtime.Gate.Rows"]
    }
  end

  @doc """
  The skills a session offers in its slash menu
  (ontic.web.threads.req.session_skills): every skill on the machine when
  the agent pins none, else its pins, which lead the menu, and a quiet
  line for each pin the harness did not load (`missing`).
  """
  attr :id, :string, required: true
  attr :pins, :list, default: []
  attr :missing, :list, default: []

  def skills(assigns) do
    ~H"""
    <div id={@id} class="grid min-w-0 gap-1">
      <p :if={@pins == []} class="text-ink">All skills on this machine.</p>
      <p :if={@pins != []} class="min-w-0 text-ink wrap-anywhere">
        <span class="font-mono">{Enum.join(@pins, ", ")}</span>
        <span class="text-graphite">first in the slash menu</span>
      </p>
      <p
        :for={pin <- @missing}
        id={@id <> "-missing-" <> pin}
        class="min-w-0 text-graphite wrap-anywhere"
      >
        <span class="font-mono">{pin}</span> did not load in this session, so the menu leaves it out.
      </p>
    </div>
    """
  end

  ## The conversation

  @doc """
  The turns of a conversation from `history/1`'s messages. Each user
  message is a prompt that starts a turn, numbered from 1 in file order;
  the agent's messages after it belong to that turn. Messages before the
  first prompt form turn 0. `earlier` is how many prompts the file holds
  from sessions this one resumed by id: those turns are left out and the
  rest are numbered from 1, so each number is the turn's seq in this
  session, the number a `harness_turn` source stores.
  """
  @spec turns([Harness.message()], non_neg_integer()) :: [map()]
  def turns(messages, earlier \\ 0) do
    messages
    |> Enum.reduce({[], 0}, fn
      %{role: :user} = m, {acc, n} -> {[%{n: n + 1, prompt: m, replies: []} | acc], n + 1}
      m, {[turn | rest], n} -> {[%{turn | replies: [m | turn.replies]} | rest], n}
      m, {[], 0} -> {[%{n: 0, prompt: nil, replies: [m]}], 0}
    end)
    |> elem(0)
    |> Enum.reverse()
    |> Enum.reject(&(earlier > 0 and &1.n <= earlier))
    |> Enum.map(fn turn ->
      seq = if turn.n == 0, do: 0, else: turn.n - earlier
      %{id: seq, seq: seq, prompt: turn.prompt, replies: Enum.reverse(turn.replies)}
    end)
  end

  @doc """
  One turn in the reader, `#t-<seq>`: its number, which links to its own
  anchor, the prompt with who sent it, then the agent's messages, the
  files a `thread.show_file` call showed where it ran
  (`ThreadComponents.shown_files/1`) and its runs of tool calls as the
  thread shows them (`ThreadComponents.activity/1`), closed, each call a
  link that opens its detail. A held call keeps
  Ontic's answer to the agent under its owner line. A followed anchor
  carries `data-hit`.
  """
  attr :id, :string, required: true
  attr :turn, :map, required: true
  attr :facts, :map, default: %{}
  attr :links, :map, default: nil, doc: "`OnticWeb.Entities` links for the replies' prose"
  attr :by, :atom, default: nil, doc: "who started the turn: :owner, :agent, :peer or :system"
  attr :mark, :any, required: true, doc: "what Ontic.Agents.Icon.mark_for/1 gives who replied"
  attr :name, :string, required: true
  attr :href, :any, default: nil, doc: "a call id to the link that opens its detail"

  attr :from, :any,
    default: nil,
    doc: "the prompt sender when known, %{name, mark}, with its machine as :instance"

  attr :day, :any,
    default: nil,
    doc: "the session's start, which the record shows: a turn on its day reads its clock alone"

  def turn(assigns) do
    ~H"""
    <article
      id={@id}
      class="grid scroll-mt-6 max-desk:scroll-mt-16 grid-cols-1 desk:grid-cols-12 gap-2 border-t border-l-2 border-t-line border-l-transparent py-3.5 pr-2 transition-colors duration-(--o-dur-settle) first-of-type:border-t-transparent data-hit:border-l-ink-2 data-hit:bg-well max-desk:data-hit:-mx-2 max-desk:data-hit:pl-2 max-desk:data-hit:pr-4 desk:gap-3"
    >
      <a
        href={"#t-#{@turn.seq}"}
        aria-label={"Turn #{@turn.seq}"}
        class="hidden desk:block desk:col-span-1 pt-0.5 text-right text-caption font-semibold text-graphite tabular-nums hover:text-ink"
      >
        {@turn.seq}
      </a>
      <div class="grid min-w-0 gap-3 desk:col-span-11">
        <div :if={@turn.prompt} class="min-w-0">
          <p class="mb-1.5 flex flex-wrap items-center gap-x-2 gap-y-1 text-body-sm">
            <.sender :if={!@from} by={@by} />
            <.who :if={@from} actor={@from.mark} size={24}>
              <b class="font-semibold">{@from.name}</b>
              <span :if={@from[:instance]} class="text-graphite">on</span>
              <.instance_tag
                :if={@from[:instance]}
                id={@id <> "-instance"}
                name={@from.instance}
              />
            </.who>
            <time :if={@turn.prompt.at} class="text-meta text-graphite tabular-nums whitespace-nowrap">
              {at_clock(@turn.prompt.at, @day)}
            </time>
          </p>
          <.prompt_text
            id={@id <> "-context"}
            seq={@turn.seq}
            context={@turn.context}
            body={@turn.body}
            command?={@turn.command?}
          />
          <ThreadComponents.image_list
            id={@id <> "-prompt-images"}
            images={@turn.prompt[:attachments] || []}
          />
          <.link
            :if={@from && @from[:helper_path]}
            navigate={@from.helper_path}
            class="inline-flex min-h-(--o-control-sm) items-center text-meta font-semibold text-ink underline underline-offset-2 max-desk:min-h-(--o-hit)"
          >
            Open helper thread
          </.link>
        </div>
        <div :if={@turn.replied?} class="min-w-0">
          <p class="mb-1.5 flex flex-wrap items-center gap-x-2 gap-y-1 text-body-sm">
            <.agent_mark mark={@mark} size={24} />
            <b class="font-semibold">{@name}</b>
            <time :if={@turn.reply_at} class="text-meta text-graphite tabular-nums whitespace-nowrap">
              {at_clock(@turn.reply_at, @day)}
            </time>
          </p>
          <div :for={{entry, index} <- Enum.with_index(@turn.entries)} class="min-w-0 [&+&]:mt-1.5">
            <ThreadComponents.message_text
              :if={entry.type == :agent}
              id={"#{@id}-reply-#{index}"}
              text={entry.text}
              facts={entry[:facts] || @facts}
              links={Map.merge(@links, entry[:names] || %{})}
            />
            <ThreadComponents.shown_images :if={entry.type == :images} entry={entry} />
            <p
              :if={entry.type == :remote_run and entry.label}
              class="flex min-w-0 items-center gap-2 text-body-sm text-graphite"
            >
              <.icon name="hero-list-bullet-micro" class="size-4 shrink-0 text-icon" />
              <span class="min-w-0 truncate">{entry.label}</span>
            </p>
            <.live_component
              :if={entry[:of]}
              module={OnticWeb.SessionLive.Shown}
              id={"#{@id}-shown-#{entry.id}"}
              entry={entry}
            />
            <OnticWeb.ThreadLive.Remote.not_shown
              :if={entry.type == :not_shown}
              entry={Map.put(entry, :head?, false)}
            />
            <%= if entry.type == :part and !entry[:of] do %>
              <%= if entry.input["kind"] == "chart" do %>
                <.live_component module={OnticWeb.SessionLive.Chart} id={entry.id} entry={entry} />
              <% else %>
                <OnticWeb.PartComponents.part entry={entry} reader />
              <% end %>
            <% end %>
            <%= if entry.type == :prepared do %>
              {Phoenix.HTML.raw(entry.html)}
            <% end %>
            <ThreadComponents.activity
              :if={entry.type == :run}
              run={entry}
              facts={@facts}
              holds={Map.get(entry, :holds, %{})}
              href={@href}
              reader
            />
          </div>
        </div>
      </div>
    </article>
    """
  end

  attr :by, :atom, default: nil

  defp sender(%{by: :peer} = assigns) do
    ~H"""
    <.who actor={:unknown} size={24}><b class="font-semibold">Unknown agent</b></.who>
    """
  end

  defp sender(%{by: by} = assigns) when by in [:system, :agent] do
    ~H"""
    <.who actor={:system} size={24}><b class="font-semibold">Ontic</b></.who>
    """
  end

  defp sender(assigns) do
    ~H"""
    <.who actor={:owner} size={24}><b class="font-semibold">You</b></.who>
    """
  end

  attr :id, :string, required: true
  attr :seq, :integer, required: true
  attr :context, :any, required: true
  attr :body, :string, required: true
  attr :command?, :boolean, required: true

  # A fresh session's first prompt opens with the context block Ontic built;
  # it folds so the prompt reads first, and opens to its exact text.
  defp prompt_text(assigns) do
    asked = Asked.split(assigns.body)

    assigns =
      assign(assigns, asked: asked, body: if(asked, do: asked.question, else: assigns.body))

    ~H"""
    <details
      :if={@context}
      id={@id}
      phx-hook={if @context == :lazy, do: "#{inspect(__MODULE__)}.PromptContext"}
      data-seq={@seq}
      class="group/ctx mb-2 rounded-md bg-well"
    >
      <summary class="flex min-h-(--o-hit) cursor-pointer list-none items-center gap-1.5 px-2.5 text-meta font-semibold text-graphite desk:min-h-(--o-control-sm) [&::-webkit-details-marker]:hidden">
        <.icon
          name="hero-chevron-right-mini"
          class="size-4 transition-transform duration-(--o-dur-quick) group-open/ctx:rotate-90"
        /> Context Ontic added
      </summary>
      <pre
        id={@id <> "-text"}
        phx-update={if @context == :lazy, do: "ignore"}
        class="max-h-96 overflow-auto border-t border-line px-3 py-2.5 font-mono text-code whitespace-pre-wrap text-ink-2 wrap-anywhere"
      >{if @context == :lazy, do: "Loading context", else: @context}</pre>
    </details>
    <p
      :if={@body != ""}
      phx-no-format
      class={[
        "max-w-(--o-measure) whitespace-pre-wrap text-ink wrap-anywhere",
        if(@command?, do: "font-mono text-code text-ink-2", else: "text-body")
      ]}
    >{@body}</p>
    <ThreadComponents.asked_about :if={@asked} id={@id <> "-about"} asked={@asked} />
    <script :type={Phoenix.LiveView.ColocatedHook} name=".PromptContext">
      export default {
        mounted() {
          const seq = this.el.dataset.seq
          const output = this.el.querySelector("pre")
          this.handleEvent("session-context-" + seq, ({text}) => {
            output.textContent = text ?? "This context could not be loaded. Close it and try again."
            this.loaded = text != null
            this.loading = false
          })
          this.onToggle = () => {
            if (this.el.open && !this.loaded && !this.loading) {
              this.loading = true
              this.pushEvent("context", {seq})
            }
          }
          this.el.addEventListener("toggle", this.onToggle)
        },
        destroyed() { this.el.removeEventListener("toggle", this.onToggle) }
      }
    </script>
    """
  end

  @doc false
  def prompt_context("<ontic-context>" <> _ = text) do
    case String.split(text, "</ontic-context>", parts: 2) do
      [context, _rest] -> context <> "</ontic-context>"
      [_whole] -> nil
    end
  end

  def prompt_context(_text), do: nil

  # A turn's time against the day the session record above it shows.
  defp at_clock(at, day) when is_binary(at) do
    case DateTime.from_iso8601(at) do
      {:ok, at, _offset} -> Stamp.stamp(at, day || DateTime.utc_now())
      _error -> ""
    end
  end

  defp at_clock(_at, _day), do: ""

  ## States

  @doc "The loading state while the reader reads the conversation from the harness."
  attr :harness, :atom, required: true

  def reading(assigns) do
    ~H"""
    <div id="reader-loading" aria-busy="true" class="grid gap-3 py-2">
      <p class="flex items-center gap-2 text-meta text-graphite">
        <.icon name={Ontic.Icons.of(:queued)} class="size-4 text-icon" />
        Loading the conversation from <.harness_name harness={@harness} />
      </p>
      <span :for={_ <- 1..3} class="block h-12 animate-pulse rounded-md bg-well"></span>
    </div>
    """
  end

  ## The way on

  @doc """
  The way on from a session: `{:thread, path}` reads Open thread and
  `{:new_chat, path}` New chat, each a button to the agent's or worker's
  thread. `id` names the button, so the page head's and the dock's differ.
  """
  attr :id, :string, required: true
  attr :go, :any, required: true, doc: "{:thread | :new_chat, path}"
  attr :size, :string, default: "md"

  def go_button(assigns) do
    ~H"""
    <.button id={@id} navigate={elem(@go, 1)} size={@size}>
      <.icon name={go_icon(@go)} class="size-4" /> {go_label(@go)}
    </.button>
    """
  end

  defp go_label({:thread, _path}), do: "Open thread"
  defp go_label({:new_chat, _path}), do: "New chat"

  defp go_icon({:thread, _path}), do: "hero-chat-bubble-left-right-mini"
  defp go_icon({:new_chat, _path}), do: "hero-pencil-square-mini"

  @doc """
  The canvas a dock at the bottom of a page outside a thread runs down
  under the phone's tab bar, as tall as main's tab bar pad. The dock
  sticks above that pad, which is taller than the tab bar, so without it
  scrolled text shows in the strip between the dock and the tab bar.
  """
  @spec tabbar_fill() :: String.t()
  def tabbar_fill,
    do:
      "max-desk:after:pointer-events-none max-desk:after:absolute max-desk:after:inset-x-0 max-desk:after:top-full max-desk:after:pb-safe-tabbar max-desk:after:bg-canvas"

  @doc """
  What stands where the composer would on a session page that can't take
  a message, `#way-on`: one line saying why and the nearest way on,
  docked at the bottom as the composer is.
  """
  attr :line, :string, required: true
  attr :go, :any, default: nil, doc: "{:thread | :new_chat, path}, or nil with no way on"

  attr :tabbar, :boolean,
    default: true,
    doc: "whether the phone's tab bar sits under it; a thread has none"

  attr :class, :any, default: nil

  def way_on(assigns) do
    ~H"""
    <div
      id="way-on-dock"
      data-band="bottom"
      class={[
        "sticky bottom-0 layer-sticky bg-linear-to-t from-canvas from-70% to-transparent pt-4 pb-2 desk:pb-4",
        @tabbar && tabbar_fill(),
        @class
      ]}
    >
      <div
        id="way-on"
        class="mx-auto flex max-w-(--o-layout-column) flex-wrap items-center gap-x-3 gap-y-1 rounded-xl border border-line bg-raised py-1.5 pr-1.5 pl-4 shadow-xs"
      >
        <p id="way-on-line" class="min-w-0 flex-1 py-2 text-body-sm text-ink-2">{@line}</p>
        <.go_button :if={@go} id="way-on-go" go={@go} size="sm" />
      </div>
    </div>
    """
  end

  @doc """
  The gone state: the harness no longer holds the session. The line names
  the path the pointer named; the record stays on the page.
  """
  attr :harness, :atom, required: true
  attr :stored, :string, default: nil

  def gone(assigns) do
    ~H"""
    <div
      id="reader-gone"
      class="flex items-start gap-3.5 rounded-xl border border-dashed border-line-strong p-5 text-body-sm text-ink-2"
    >
      <Glyphs.kind_glyph kind={:note} marks={[:gone]} class="size-7 shrink-0" />
      <div>
        <p class="mb-1.5 text-body font-semibold text-ink">
          <.harness_name harness={@harness} /> no longer has this conversation.
        </p>
        <p :if={@stored}>
          It was saved at <code class="rounded-xs bg-well px-1 font-mono text-code break-all">{@stored}</code>.
        </p>
      </div>
    </div>
    """
  end
end
