defmodule OnticWeb.SwarmComponents do
  @moduledoc """
  A swarm on the page of the thread that coordinates it (ontic.web.threads.req.swarm_card): its
  card where it was started, and its section in the Inspector's Activity.

  Both draw the view of `OnticWeb.ThreadLive.Swarm`, which holds the goal, the members and the
  newest post.
  """
  use OnticWeb, :html

  import OnticWeb.ShellComponents, only: [badge: 1, harness_slot: 1]

  alias Ontic.Agents.Presence
  alias Ontic.Stamp
  alias OnticWeb.{DiffComponents, Markdown, ShellComponents, ThreadComponents}

  @shown 5
  @order [:waiting, :stuck, :working, :idle, :off, :unknown]

  attr :swarm, :map, required: true
  attr :all?, :boolean, default: false, doc: "whether the members past the fifth show"
  attr :href, :string, default: nil, doc: "opens its board, nil where the page has none"
  attr :linked, :string, default: nil, doc: "the machine that runs its thread, when not this one"

  @doc "The card: who works on it and how, the first five by urgency, and the newest post."
  def card(assigns) do
    members = by_urgency(assigns.swarm.members)
    more = if assigns.all?, do: 0, else: max(length(members) - @shown, 0)
    {kind, word} = rollup(assigns.swarm)

    assigns =
      assign(assigns,
        shown: Enum.take(members, length(members) - more),
        more: more,
        kind: kind,
        word: word,
        dom: "swarm-" <> assigns.swarm.id
      )

    ~H"""
    <section id={@dom} data-entry="swarm" class="o-council">
      <header>
        <h3 class="line-clamp-2">
          <.link
            :if={@href}
            id={@dom <> "-open"}
            patch={@href}
            class="underline underline-offset-2 max-desk:flex max-desk:min-h-(--o-hit) max-desk:items-center"
          >
            Swarm on {@swarm.goal}
          </.link>
          <%= if !@href do %>
            Swarm on {@swarm.goal}
          <% end %>
        </h3>
        <ShellComponents.lamp kind={@kind} variant={:text}>{@word}</ShellComponents.lamp>
      </header>
      <ul phx-no-format><li :for={m <- @shown} id={@dom <> "-" <> m.handle}><.member_row member={m} to={m.path || if(!@linked, do: "/workers")} /></li></ul>
      <div :if={@more > 0} class="px-1 pb-1">
        <.button
          id={@dom <> "-more"}
          type="button"
          intent={:tertiary}
          size="xs"
          phx-click="swarm_more"
          phx-value-id={@swarm.id}
          class="justify-start gap-1.5"
        >
          <.icon name="hero-chevron-right-micro" class="size-3.5 text-icon" />
          <span class="text-graphite">{@more} more</span>
        </.button>
      </div>
      <p :if={@swarm.newest} id={@dom <> "-newest"} class="px-3 pb-2 text-meta text-graphite">
        <span class="line-clamp-2">
          <span class="font-semibold text-ink">{author(@swarm.newest.from)}</span> {@swarm.newest.text}
        </span>
      </p>
    </section>
    """
  end

  attr :member, :map, required: true
  attr :to, :string, default: nil, doc: "nil for one that has no page on this machine"

  defp member_row(%{to: nil} = assigns) do
    ~H"""
    <div class="o-council-row"><.member_words member={@member} /></div>
    """
  end

  defp member_row(assigns) do
    ~H"""
    <.link navigate={@to} class="o-council-row">
      <.member_words member={@member} /><span class="hero-chevron-right-micro"></span>
    </.link>
    """
  end

  defp member_words(assigns) do
    ~H"""
    <.harness_mark :if={@member.harness} harness={@member.harness} /><span phx-no-format><b>@{@member.handle}</b><i>{@member.title}</i></span><.instance_tag
      :if={@member.machine}
      name={@member.machine}
      variant={:pill}
    /><.member_state member={@member} />
    """
  end

  attr :swarms, :list, required: true, doc: "each with `href`, which opens its board"

  @doc "The Swarm section of Activity, above the workers: the goal and how many do what."
  def activity(assigns) do
    ~H"""
    <section id="inspector-swarm" class="grid min-w-0 grid-cols-1 gap-2">
      <h3 class="flex items-center gap-2 text-meta font-semibold text-graphite">Swarm</h3>
      <ul class="grid min-w-0 grid-cols-1 gap-2">
        <li
          :for={swarm <- @swarms}
          id={"insp-swarm-" <> swarm.id}
          class="flex items-center justify-between gap-2 rounded-lg border border-line bg-raised px-3 py-2 text-meta"
        >
          <span class="grid min-w-0 flex-1 grid-cols-1">
            <span class="truncate font-semibold text-ink">{upcase_first(swarm.goal)}</span>
            <span class="truncate text-caption text-graphite">{counts(swarm.members)}</span>
          </span>
          <.button size="xs" intent={:secondary} patch={swarm.href}>Open board</.button>
        </li>
      </ul>
    </section>
    """
  end

  attr :swarm, :map, required: true
  attr :board, :map, required: true, doc: "from `OnticWeb.ThreadLive.Swarm.open/3`"
  attr :close, :string, required: true
  attr :linked, :string, default: nil, doc: "the machine that has the board, when not this one"

  @doc """
  The opened board: every post, who is in the swarm, and what they changed and made. The
  field writes a post as the owner. `@` in it offers the members, and the ones they pick go to
  the server beside the text.

  The board of a linked machine (`OnticWeb.ThreadLive.RemoteBoard`) is read here, and written on
  and stopped there. Its `error` says why nothing newer came.
  """
  def board(%{swarm: nil} = assigns) do
    ~H"""
    <.sheet
      id="swarm-room"
      close={JS.patch(@close)}
      desk={:drawer}
      detents={[:large]}
      pad={false}
      role="dialog"
      aria-label="Swarm"
    >
      <div class="p-4">
        <p
          :if={!@board.error}
          id="swarm-loading"
          role="status"
          class="flex items-center gap-2 text-graphite"
        >
          <.spinner /> Loading the board
        </p>
        <.board_error :if={@board.error} words={@board.error} />
      </div>
    </.sheet>
    """
  end

  def board(assigns) do
    {kind, _word} = rollup(assigns.swarm)
    acts? = assigns.linked == nil or assigns.board.acts?
    closed? = Enum.any?(assigns.swarm.members, & &1[:closed?])

    assigns =
      assign(assigns,
        kind: kind,
        over?: assigns.swarm.status != :running,
        acts?: acts?,
        closed?: closed?
      )

    ~H"""
    <.sheet
      id="swarm-room"
      close={JS.patch(@close)}
      desk={:drawer}
      detents={[:large]}
      key={@swarm.id}
      keep="#worker-peek-drawer"
      pad={false}
      role="dialog"
      aria-labelledby="swarm-title"
      class="desk:w-full!"
    >
      <header class="flex shrink-0 items-center gap-3 border-b border-line px-4 pb-3 desk:pt-4">
        <div class="min-w-0 flex-1">
          <h2 id="swarm-title" class="line-clamp-2 text-lead font-semibold wrap-anywhere text-ink">
            Swarm on {@swarm.goal}
          </h2>
          <ShellComponents.lamp kind={@kind} variant={:text} class="whitespace-normal!">
            {if @over?, do: ended(@swarm.status), else: counts(@swarm.members)}
          </ShellComponents.lamp>
        </div>
        <.icon_button
          id="swarm-close"
          icon="hero-x-mark"
          label="Close board"
          phx-click={JS.patch(@close)}
        />
      </header>
      <div :if={@board[:error]} class="shrink-0 border-b border-line px-4 py-3">
        <.board_error words={@board.error} />
      </div>
      <.elsewhere
        :if={@swarm.home}
        home={@swarm.home}
        members={@swarm.members}
        linked={@linked}
      />
      <div :if={!@swarm.home} class="flex min-h-0 flex-1 flex-col">
        <.segmented
          id="swarm-tabs"
          label="Swarm"
          value={@board.tab}
          name="tab"
          on_pick="swarm_tab"
          class="m-2 shrink-0"
          options={[
            %{value: "board", label: "Board"},
            %{value: "members", label: "Members"},
            %{value: "artifacts", label: "Artifacts"}
          ]}
        />
        <div
          id={"swarm-body-" <> @board.tab}
          phx-hook=".SwarmFollow"
          data-follow={@board.tab == "board"}
          class="min-h-0 min-w-0 flex-1 overflow-y-auto overscroll-contain px-4 pt-3 pb-3"
        >
          <div class="mx-auto grid w-full max-w-(--o-layout-column) min-w-0 grid-cols-1 content-start gap-5">
            <p
              :if={@board.tab == "board" and @board[:loaded?] == false and !@board.error}
              id="swarm-loading"
              role="status"
              class="flex items-center gap-2 text-body-sm text-graphite"
            >
              <.spinner size="sm" /> Loading
            </p>
            <.posts
              :if={@board.tab == "board" and @board[:loaded?] != false}
              board={@board}
              members={@swarm.members}
              over?={@over?}
              writes?={!@over? and @acts?}
            />
            <.members :if={@board.tab == "members"} members={@swarm.members} linked={@linked} />
            <.artifacts
              :if={@board.tab == "artifacts"}
              found={@board.found}
              opened={@board.opened}
            />
          </div>
        </div>
        <script :type={Phoenix.LiveView.ColocatedHook} name=".SwarmFollow">
          // The board opens at its newest post and stays there while they read the end.
          // Earlier posts come in above without moving the one they read.
          export default {
            mounted() { if (this.el.dataset.follow !== undefined) this.el.scrollTop = this.el.scrollHeight },
            beforeUpdate() {
              const el = this.el
              this.fromEnd = el.scrollHeight - el.scrollTop
              this.first = el.querySelector("[data-post]")?.id
              this.atEnd = this.fromEnd - el.clientHeight <= 1
            },
            updated() {
              if (this.el.dataset.follow === undefined) return
              const first = this.el.querySelector("[data-post]")?.id
              if (first !== this.first) this.el.scrollTop = this.el.scrollHeight - this.fromEnd
              else if (this.atEnd) this.el.scrollTop = this.el.scrollHeight
            }
          }
        </script>
      </div>
      <.write
        :if={@board.tab == "board" and not @over? and !@swarm.home and @acts?}
        members={@swarm.members}
        say={@board.say}
      />
      <.foot :if={!@swarm.home and @acts? and !@closed?} swarm={@swarm} board={@board} />
      <p
        :if={!@swarm.home and @acts? and @closed?}
        id="swarm-stays"
        class="shrink-0 border-t border-line px-4 py-3 pb-safe-sheet text-pretty text-body-sm text-graphite"
      >
        {if @over?, do: "Delete this board", else: "Stop this swarm"} on {@linked}. It has a member that {@linked} does not share with this machine.
      </p>
      <p
        :if={!@swarm.home and !@acts? and @board.loaded?}
        id="swarm-older"
        class="shrink-0 border-t border-line px-4 py-3 pb-safe-sheet text-pretty text-body-sm text-graphite"
      >
        {@linked} runs an older Ontic. To write on the board, stop the swarm or delete the board,
        update it or open Ontic there.
      </p>
    </.sheet>
    """
  end

  attr :words, :string, required: true

  defp board_error(assigns) do
    ~H"""
    <.failure id="swarm-failure" failure={%{}} linked>
      {@words}
      <:retry>
        <.button size="sm" type="button" phx-click="swarm_retry">Retry</.button>
      </:retry>
    </.failure>
    """
  end

  attr :swarm, :map, required: true
  attr :board, :map, required: true

  # A swarm that runs can be stopped here, and one that is over can lose its board. Each asks
  # once and says what happens. A question about the other one is gone when the swarm ends.
  defp foot(assigns) do
    does = if assigns.swarm.status == :running, do: :stop, else: :delete

    assigns =
      assign(assigns,
        does: does,
        asks?: assigns.board.asks == does,
        # A linked machine takes a moment to answer.
        doing?: assigns.board[:doing] == does,
        newest: newest(assigns),
        label: if(does == :stop, do: "Stop swarm", else: "Delete board")
      )

    ~H"""
    <footer id="swarm-foot" class="shrink-0 border-t border-line px-4 py-3 pb-safe-sheet">
      <.refusal :if={@board.refused} id="swarm-refused" class="mb-2">{@board.refused}</.refusal>
      <.button
        :if={!@asks?}
        id={"swarm-#{@does}"}
        type="button"
        intent={:tertiary}
        class="-ml-2.5"
        phx-click="swarm_ask"
        phx-value-to={@does}
      >
        {@label}
      </.button>
      <div :if={@asks?} id="swarm-asks" class="grid gap-3">
        <p :if={@does == :stop} class="text-pretty text-body-sm text-ink">
          Stop this swarm? {stops(@swarm.members)} Their threads, branches and worktrees stay, and so does the board.
        </p>
        <p :if={@does == :delete} class="text-pretty text-body-sm text-ink">
          Delete this board for good? {goes(@newest)} The members' threads, branches and worktrees stay.
        </p>
        <div class="flex flex-wrap justify-end gap-2">
          <.button
            id="swarm-keep"
            type="button"
            intent={:tertiary}
            phx-click="swarm_keep"
            phx-mounted={JS.focus()}
          >
            Cancel
          </.button>
          <.button
            id={"swarm-#{@does}-now"}
            type="button"
            intent={:irreversible}
            phx-click={"swarm_#{@does}_now"}
            phx-disable-with={if @does == :stop, do: "Stopping", else: "Deleting"}
            disabled={@doing?}
          >
            {cond do
              !@doing? -> @label
              @does == :stop -> "Stopping"
              true -> "Deleting"
            end}
          </.button>
        </div>
      </div>
    </footer>
    """
  end

  # The number of the last post says how many go. A linked machine sends it with each page.
  defp newest(%{board: %{read: {_first, last}}}), do: %{n: last}
  defp newest(%{board: %{read: nil}}), do: nil
  defp newest(%{swarm: swarm}), do: swarm.newest

  defp stops([]), do: "It has no members yet."

  defp stops(members) do
    now =
      if match?([_], members),
        do: "Its one member ends",
        else: "Its #{length(members)} members end"

    there = members |> Enum.map(& &1.machine) |> Enum.filter(& &1) |> Enum.uniq()

    now <>
      " work at once." <>
      if(there == [],
        do: "",
        else: " On #{Enum.join(there, ", ")} that waits until the machine is awake."
      )
  end

  defp goes(nil), do: "Its list of members goes."
  defp goes(%{n: 1}), do: "Its one post and its list of members go."
  defp goes(%{n: n}), do: "Its #{n} posts and its list of members go."

  attr :home, :map, required: true
  attr :members, :list, required: true
  attr :linked, :string, default: nil

  # The one copy of the board stays on the machine where the swarm began.
  defp elsewhere(assigns) do
    ~H"""
    <div class="min-h-0 min-w-0 flex-1 overflow-y-auto overscroll-contain px-4 pt-4 pb-3">
      <div class="mx-auto grid w-full max-w-(--o-layout-column) min-w-0 grid-cols-1 content-start gap-5">
        <div id="swarm-home" class="flex flex-wrap items-center gap-x-3 gap-y-2 text-body-sm">
          <p class="min-w-0 grow basis-56 text-pretty wrap-anywhere">
            The board is on {@home.machine}. To read it, write on it or stop the swarm, open Ontic
            on {@home.machine} itself.
          </p>
          <.button :if={@home.path} id="swarm-home-open" size="sm" navigate={@home.path}>
            Open thread on {@home.machine}
          </.button>
        </div>
        <.members members={@members} linked={@linked} />
      </div>
    </div>
    """
  end

  defp ended(status), do: status |> Atom.to_string() |> String.capitalize()

  attr :members, :list, required: true
  attr :say, :string, default: nil

  # Only a name picked from the list, or typed out in the field, wakes. Pasted text wakes nobody.
  defp write(assigns) do
    options =
      for m <- assigns.members,
          do: %{value: m.handle, label: "@" <> m.handle, description: m.title, anywhere: true}

    handles = Enum.map_join(assigns.members, ",", & &1.handle)

    assigns =
      assign(assigns, options: options, handles: handles, key: :erlang.phash2(handles))

    ~H"""
    <ThreadComponents.composer
      size={:compact}
      slug="swarm"
      field_name="post"
      submit="swarm_post"
      accepted="swarm:posted"
      placeholder="Write on the board"
    >
      <.refusal :if={@say} id="swarm-say" class="mb-2">{@say}</.refusal>
      <.combobox
        id={"swarm-names-#{@key}"}
        label="Members"
        for="#swarm-input"
        prefix="@"
        anywhere
        options={@options}
        empty="No member has that name."
        up
        class="absolute inset-x-4 top-0"
      />
      <div
        id={"swarm-to-#{@key}"}
        phx-hook=".SwarmNames"
        phx-update="ignore"
        data-handles={@handles}
        hidden
      >
        <input type="hidden" name="to" value="" />
      </div>
      <script :type={Phoenix.LiveView.ColocatedHook} name=".SwarmNames">
        export default {
          mounted() {
            const form = this.el.closest("form")
            const field = form.querySelector("textarea")
            const to = this.el.querySelector("input")
            const known = new Set(this.el.dataset.handles.split(",").filter(Boolean))
            const named = /(?:^|\s)@([a-z0-9][a-z0-9_-]*)/g
            let picked = new Set()
            let typed = false
            const write = () => {
              const there = new Set([...field.value.matchAll(named)].map(m => m[1]))
              picked = new Set([...picked].filter(name => there.has(name)))
              to.value = [...picked].join(",")
            }
            // The name that ends at the caret, once a character closed it or they send.
            const close = done => {
              const before = field.value.slice(0, field.selectionStart ?? field.value.length)
              const m = before.match(done ? /(?:^|\s)@([a-z0-9][a-z0-9_-]*)$/ : /(?:^|\s)@([a-z0-9][a-z0-9_-]*)[\s,.:;!?)]$/)
              if (m && known.has(m[1])) picked.add(m[1])
            }
            this.on = [
              [form, "combobox:pick", e => { if (known.has(e.detail.value)) { picked.add(e.detail.value); write() } }],
              [field, "input", e => { typed = !!e.inputType?.startsWith("insertText"); if (typed) close(false); write() }],
              [form, "submit", () => { if (typed) close(true); write() }, true],
            ]
            for (const [el, name, run, capture] of this.on) el.addEventListener(name, run, capture)
            // They may write the next post while a linked machine still takes this one.
            this.handleEvent("swarm:posted", ({text}) => {
              const now = field.value.trim()
              if (text == null || now === "" || now === text) { picked = new Set(); typed = false }
              write()
            })
          },
          destroyed() { for (const [el, name, run, capture] of this.on) el.removeEventListener(name, run, capture) }
        }
      </script>
    </ThreadComponents.composer>
    """
  end

  attr :board, :map, required: true
  attr :members, :list, required: true
  attr :over?, :boolean, required: true
  attr :writes?, :boolean, required: true, doc: "whether the field stands under them"

  defp posts(assigns) do
    assigns = assign(assigns, harness: Map.new(assigns.members, &{&1.handle, &1.harness}))

    ~H"""
    <.button
      :if={@board.earlier?}
      id="swarm-earlier"
      type="button"
      intent={:tertiary}
      size="sm"
      phx-click="swarm_earlier"
      class="justify-self-center"
    >
      Earlier posts
    </.button>
    <.empty_state :if={@board.posts == []} id="swarm-empty" icon="hero-chat-bubble-left-right">
      {cond do
        @over? -> "This swarm ended without a post. Its members keep their threads."
        @writes? -> "No posts yet. Write the first one below."
        true -> "No posts yet."
      end}
      <:action :if={!@writes?}>
        <.see_members />
      </:action>
    </.empty_state>
    <%= for post <- @board.posts do %>
      <div :if={post.from == :ontic} id={"swarm-post-#{post.n}"} data-post>
        <ThreadComponents.entry entry={%{id: "swarm-line-#{post.n}", type: :system, text: post.text}} />
      </div>
      <article
        :if={post.from != :ontic}
        id={"swarm-post-#{post.n}"}
        data-post
        class="grid min-w-0 gap-2"
      >
        <p class="flex min-w-0 items-center gap-2 text-meta text-graphite">
          <span class="inline-flex min-w-0 items-center gap-1.5">
            <.harness_mark :if={@harness[post.from]} harness={@harness[post.from]} />
            <span class="min-w-0 wrap-anywhere">
              <span class="font-semibold text-ink">{author(post.from)}</span>
              <span :if={post.to != []} data-to>
                to
                <span class="font-semibold text-ink">{Enum.map_join(post.to, ", ", &author/1)}</span>
              </span>
            </span>
          </span>
          <time class="ml-auto shrink-0 tabular-nums">{Stamp.stamp(post.at)}</time>
        </p>
        <%= for {part, i} <- Enum.with_index(post.parts) do %>
          <div :if={is_binary(part)} class="md-prose min-w-0 text-body-sm wrap-anywhere">
            {raw(Markdown.to_html(part, from: OnticWeb.PageLinks.from()))}
          </div>
          <.change :if={is_map(part)} change={part} id={"swarm-diff-#{post.n}-#{i}"} />
        <% end %>
        <ThreadComponents.shown_images
          :if={post.images != []}
          entry={%{id: "swarm-post-#{post.n}", images: post.images}}
        />
        <div
          :if={post.changes != []}
          class="grid min-w-0 grid-cols-1 divide-y divide-line overflow-hidden rounded-lg border border-line bg-raised"
        >
          <.file
            :for={file <- post.changes}
            file={file}
            by={post.from}
            at={"p#{post.n}"}
            opened={@board.opened}
          />
        </div>
      </article>
    <% end %>
    """
  end

  attr :file, :map, required: true
  attr :by, :string, required: true, doc: "the member whose branch holds it"
  attr :at, :string, required: true, doc: "where the row stands: a post or Artifacts"
  attr :opened, :map, required: true

  # A changed file opens on a click with the lines of the branch as it is now.
  defp file(assigns) do
    key = OnticWeb.ThreadLive.Swarm.file_key(assigns.at, assigns.by, assigns.file.path)
    assigns = assign(assigns, key: key, lines: assigns.opened[key])

    ~H"""
    <div class="min-w-0">
      <DiffComponents.file_row
        file={@file}
        index={@key}
        open={@lines != nil}
        event="swarm_file"
        target={nil}
        phx-value-by={@by}
        phx-value-at={@at}
      />
      <div :if={@lines} id={"diff-lines-" <> @key}>
        <p
          :if={@lines == :loading}
          class="flex items-center gap-2 px-4 pb-2 text-meta text-graphite"
        >
          <.spinner size="sm" /> Loading
        </p>
        <p :if={is_binary(@lines)} class="px-4 pb-2 text-meta text-graphite">{@lines}</p>
        <DiffComponents.lines
          :if={is_map(@lines)}
          reading
          id={"swarm-lines-" <> @key}
          path={@file.path}
          lines={@lines.lines}
          target={nil}
        />
        <p :if={is_map(@lines) and @lines.cut > 0} class="px-4 py-2 text-meta text-graphite">
          {@lines.cut} more lines
        </p>
      </div>
    </div>
    """
  end

  attr :change, :map, required: true
  attr :id, :string, required: true

  defp change(assigns) do
    ~H"""
    <div class="min-w-0 overflow-hidden rounded-lg border border-line bg-raised">
      <div class="px-4 py-2"><DiffComponents.file_parts file={@change.file} /></div>
      <DiffComponents.lines
        reading
        id={@id}
        path={@change.file.path}
        lines={@change.lines}
        target="#swarm-room"
      />
    </div>
    """
  end

  attr :members, :list, required: true
  attr :linked, :string, default: nil

  defp members(assigns) do
    assigns =
      assign(assigns,
        groups:
          for(
            state <- @order,
            found = Enum.filter(assigns.members, &(&1.presence == state)),
            found != [],
            do: {word(state), found}
          )
      )

    ~H"""
    <section :for={{title, members} <- @groups} class="grid min-w-0 grid-cols-1">
      <h3 class="flex items-center gap-2 px-1 pb-1 text-meta font-semibold text-graphite">
        {title}
        <.badge tone={:quiet}>{length(members)}</.badge>
      </h3>
      <div class="grid min-w-0 grid-cols-1 divide-y divide-line">
        <div
          :for={m <- members}
          id={"swarm-member-" <> m.handle}
          class="flex min-w-0 items-center gap-1 max-desk:gap-2"
        >
          <%!-- A member that still starts has no thread, so its row leads to Workers. --%>
          <.link
            :if={m.path || !@linked}
            navigate={m.path || "/workers"}
            title={if m.path, do: "Open thread", else: "Open workers"}
            class="flex min-h-(--o-hit) min-w-0 flex-1 items-center gap-2 rounded-md px-1 py-2 text-left text-meta hover:bg-hover"
          >
            <.member_line member={m} />
            <span aria-hidden="true" class="flex shrink-0 text-icon">
              <.icon name="hero-chevron-right-micro" />
            </span>
          </.link>
          <%!-- On a linked machine it has no page here before it has a thread. --%>
          <div
            :if={!m.path && @linked}
            class="flex min-h-(--o-hit) min-w-0 flex-1 items-center gap-2 px-1 py-2 text-meta"
          >
            <.member_line member={m} />
          </div>
          <.icon_button
            :if={peeks?(m, @linked)}
            id={"swarm-peek-" <> m.handle}
            icon="hero-eye-micro"
            label={"Peek at " <> m.title}
            title="Peek"
            size="sm"
            phx-click={if @linked, do: "peek_linked_worker", else: "peek_worker"}
            phx-value-ticket={m.ref}
          />
          <%!-- Keeps the chevrons in one column. --%>
          <span
            :if={!peeks?(m, @linked)}
            aria-hidden="true"
            class="w-(--o-control-sm) shrink-0 max-desk:w-(--o-hit)"
          >
          </span>
        </div>
      </div>
    </section>
    """
  end

  # A linked machine answers Peek for its own workers alone, and an older one for none.
  defp peeks?(%{machine: nil, ref: ref} = member, linked) when ref != nil,
    do: linked == nil or member[:peek?] == true

  defp peeks?(_member, _linked), do: false

  attr :member, :map, required: true

  defp member_line(assigns) do
    ~H"""
    <.agent_mark mark={@member.mark} size={24} presence={@member.presence} />
    <span class="grid min-w-0 flex-1 grid-cols-1">
      <span class="line-clamp-2 text-body-sm font-semibold wrap-anywhere text-ink">
        {@member.title}
      </span>
      <span class="flex min-w-0 flex-wrap gap-x-2 text-caption text-graphite">
        <span class="min-w-0 wrap-anywhere">@{@member.handle}</span>
        <span class={["shrink-0", presence_ink(@member.presence)]}>{word(@member.presence)}</span>
      </span>
    </span>
    <.instance_tag :if={@member.machine} name={@member.machine} variant={:pill} />
    <.harness_slot harness={@member.harness} />
    """
  end

  attr :found, :any, required: true, doc: "nil while the worktrees are read"
  attr :opened, :map, required: true

  defp artifacts(%{found: nil} = assigns) do
    ~H"""
    <div id="swarm-artifacts-loading" class="flex items-center gap-2 text-body-sm text-graphite">
      <.spinner size="sm" /> Loading
    </div>
    """
  end

  defp artifacts(%{found: %{failure: _failure}} = assigns) do
    ~H"""
    <.failure
      id="swarm-artifacts-failure"
      failure={@found.failure || %{}}
      linked={@found.failure == nil}
    >
      {@found[:words] || "Ontic could not read what the members changed."}
      <:retry><.read_again id="swarm-artifacts-retry" /></:retry>
    </.failure>
    """
  end

  defp artifacts(assigns) do
    ~H"""
    <.empty_state
      :if={Enum.all?([:changes, :images, :unread, :failed], &(@found[&1] == []))}
      id="swarm-artifacts-none"
      icon="hero-document-text"
    >
      No changed files or pictures. A member's thread shows what it did.
      <:action><.see_members /></:action>
    </.empty_state>
    <div
      :if={@found.unread != []}
      id="swarm-artifacts-unread"
      class="flex min-w-0 flex-wrap items-center gap-x-3 gap-y-2 px-1"
    >
      <div class="grid min-w-0 grow basis-56 gap-1">
        <p
          :for={member <- @found.unread}
          id={"swarm-unread-" <> member.handle}
          class="min-w-0 break-words text-body-sm text-graphite"
        >
          The files of <span class="font-semibold">@{member.handle}</span>
          are on {member.unread}, and {member.unread} does not answer now.
        </p>
      </div>
      <.read_again id="swarm-artifacts-retry" />
    </div>
    <.failure
      :for={member <- @found.failed}
      id={"swarm-failed-" <> member.handle}
      failure={member.failure || %{}}
      linked={member.failure == nil}
      class="px-1"
    >
      {failed_words(member)}
      <:retry><.read_again id={"swarm-retry-" <> member.handle} /></:retry>
    </.failure>
    <section
      :for={change <- @found.changes}
      id={"swarm-changes-" <> change.handle}
      class="grid min-w-0 grid-cols-1"
    >
      <h3 class="flex min-w-0 items-center gap-2 px-1 pb-1 text-meta font-semibold text-graphite">
        @{change.handle}
        <span class="min-w-0 truncate font-mono font-normal">{change.branch}</span>
        <.badge tone={:quiet}>{length(change.files)}</.badge>
      </h3>
      <div class="grid min-w-0 grid-cols-1 divide-y divide-line overflow-hidden rounded-lg border border-line bg-raised">
        <.file :for={file <- change.files} file={file} by={change.handle} at="a" opened={@opened} />
      </div>
    </section>
    <section
      :for={{handle, images} <- @found.images}
      id={"swarm-images-" <> handle}
      class="grid min-w-0 grid-cols-1 gap-2"
    >
      <h3 class="px-1 text-meta font-semibold text-graphite">@{handle}</h3>
      <ThreadComponents.shown_images
        :if={images.shown != []}
        entry={%{id: "swarm-shown-" <> handle, images: images.shown}}
      />
      <div :if={images.made != []} class="flex min-w-0 flex-wrap gap-2">
        <a
          :for={image <- images.made}
          href={image.href}
          target="_blank"
          rel="noopener"
          class="max-w-full"
        >
          <img
            src={image.href}
            alt={image.name}
            data-image={image.href}
            data-image-name={image.name}
            loading="lazy"
            class="max-h-60 max-w-full rounded-md border border-line object-contain"
          />
        </a>
      </div>
    </section>
    """
  end

  defp failed_words(%{why: :slow, handle: handle}),
    do: "Reading what @#{handle} changed took too long."

  defp failed_words(%{why: :crash, handle: handle}),
    do: "Ontic could not read what @#{handle} changed."

  defp failed_words(%{why: why, handle: handle}),
    do: "Ontic could not read what @#{handle} changed. #{why}"

  attr :id, :string, required: true

  # The page reads the worktrees each time Artifacts is picked, so both of these pick a tab.
  defp read_again(assigns) do
    ~H"""
    <.button
      id={@id}
      type="button"
      size="sm"
      phx-click="swarm_tab"
      phx-value-tab="artifacts"
    >
      Retry
    </.button>
    """
  end

  defp see_members(assigns) do
    ~H"""
    <.button
      id="swarm-see-members"
      type="button"
      size="sm"
      phx-click="swarm_tab"
      phx-value-tab="members"
    >
      See members
    </.button>
    """
  end

  attr :member, :map, required: true

  defp member_state(assigns) do
    ~H"""
    <ShellComponents.lamp kind={lamp_kind(@member.presence)} variant={:text}>
      {word(@member.presence)}
    </ShellComponents.lamp>
    """
  end

  defp presence_ink(:working), do: "text-live-ink"
  defp presence_ink(:waiting), do: "text-turn-ink"
  defp presence_ink(:stuck), do: "text-stuck-ink"
  defp presence_ink(_quiet), do: nil

  # A machine that only connects to this one does not list what its workers do.
  defp word(:unknown), do: "No state"
  defp word(presence), do: Presence.word(presence)

  @doc "How many members do what, as one line."
  @spec counts([map()]) :: String.t()
  def counts(members) do
    words = [
      working: "working",
      waiting: "waiting on you",
      stuck: "stuck",
      idle: "idle",
      off: "off",
      unknown: "with no state"
    ]

    found = Enum.frequencies_by(members, & &1.presence)
    Enum.map_join(for({state, word} <- words, n = found[state], do: "#{n} #{word}"), ", ", & &1)
  end

  defp by_urgency(members) do
    Enum.sort_by(members, &Enum.find_index(@order, fn state -> state == &1.presence end))
  end

  defp rollup(%{status: status}) when status in [:finished, :stopped],
    do: {"quiet", ended(status)}

  defp rollup(%{members: members}) do
    here = Enum.map(members, & &1.presence)
    presence = Enum.find(@order, :idle, &(&1 in here))
    {lamp_kind(presence), word(presence)}
  end

  defp lamp_kind(:waiting), do: "turn"
  defp lamp_kind(:working), do: "live"
  defp lamp_kind(:stuck), do: "stuck"
  defp lamp_kind(_quiet), do: "quiet"

  @doc "Who wrote a post: a member's @handle, the owner or Ontic."
  @spec author(String.t() | atom()) :: String.t()
  def author(:owner), do: "You"
  def author(:ontic), do: "Ontic"
  def author(handle), do: "@" <> handle

  defp upcase_first(<<first::utf8, rest::binary>>), do: String.upcase(<<first::utf8>>) <> rest
  defp upcase_first(text), do: text
end
