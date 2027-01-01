defmodule OnticWeb.ThreadLive.ContextMenu do
  @moduledoc """
  A thread message's context menu (ontic.web.threads.req.message_menu),
  #msg-ctx-menu: a right click on the owner's prompt or on a finished reply,
  or the reply's More actions button, opens it at the pointer. Its
  actions: Quote in reply, Copy message, Copy reference (the link to the
  message's turn in the session that ran it,
  ontic.web.threads.req.message_reference), Send to another agent, Ask in
  side chat, and Ask Operator about this on a message where a session ran it,
  which puts the message and its reference on the Operator's composer for
  them to finish
  (ontic.web.threads.req.message_diagnose). ThreadLive holds it as `msg_ctx` and the Send sheet
  as `forward_msg`, both nil until they open them, so a thread at rest
  carries none of it.

  A right click on a project, agent, thread or session a reply links
  (ontic.web.threads.req.entity_links) leads the menu with Open <name>,
  Copy link and, for a thread or session, Copy id, then the reply's own
  items. The browser names the link by its href, and the menu opens only
  for a link the page itself drew.

  Send to another agent never sends anything itself: it puts the message
  as a quote chip on the target thread's composer, with their note in its
  field, and opens that thread, so they read it over and send it there,
  where the domain rule and every launch check apply as usual.
  """
  use OnticWeb, :html

  import OnticWeb.ShellComponents, only: [lamp: 1]

  alias Ontic.Agents
  alias Ontic.Fleet.{Remote, Store}
  alias Ontic.Threads.Asked
  alias OnticWeb.Live.Shell

  # How much of the message Ask in side chat names.
  @gist 120

  @doc """
  The menu for the message the browser named: `kind` "you" (their prompt,
  `id` its entry, `text` its words as shown) or "run" (a finished turn,
  `id` its run), at `x` and `y`. A clipped or folded prompt reads in full
  from `long_prompts`; a reply reads from its run. `entity` is the href of
  a link the reply drew, which leads the menu with its items, alone when
  the turn still runs. `image` is the image they clicked, which leads it
  too. Nil when the message is gone or holds no words and neither was clicked.
  """
  @spec open(map(), map()) :: map() | nil
  def open(assigns, %{"kind" => kind, "id" => id} = params) when is_binary(id) or is_nil(id) do
    point = point(params)
    entity = entity(assigns, params["entity"])
    image = image(params["image"])

    case message(assigns, kind, id, params["text"]) do
      %{text: text} = message when text != "" ->
        message |> Map.merge(point) |> Map.merge(%{entity: entity, image: image})

      _none when entity != nil or image != nil ->
        Map.merge(%{kind: :entity, id: nil, text: "", entity: entity, image: image}, point)

      _none ->
        nil
    end
  end

  def open(_assigns, _params), do: nil

  @doc """
  The menu for a message of a linked machine's `thread`: its `text` and time as the page
  drew them, and the `reference` that opens the thread on it. `drawn` holds the `links` of the
  page and its `domain_focus`, for a name that was clicked.
  """
  @spec linked(map(), {String.t() | nil, DateTime.t() | nil}, map(), String.t() | nil, map()) ::
          map() | nil
  def linked(params, {text, at}, thread, reference, drawn) do
    text = String.trim(text || "")
    image = image(params["image"])
    entity = entity(drawn, params["entity"])

    author =
      if params["kind"] == "you",
        do: %{kind: :you, text: Asked.question(text), by: "owner", label: "You"},
        else: %{
          kind: :run,
          text: OnticWeb.Markdown.copy_text(text),
          by: "agent",
          label: thread.name,
          mark: thread.mark,
          harness: thread.runs[:harness]
        }

    cond do
      text != "" ->
        author
        |> Map.merge(point(params))
        |> Map.merge(%{id: params["id"], at: at, session: nil, reference: reference})
        |> Map.merge(%{entity: entity, image: image})

      entity != nil or image != nil ->
        Map.merge(
          %{kind: :entity, id: nil, text: "", entity: entity, image: image},
          point(params)
        )

      true ->
        nil
    end
  end

  defp point(params),
    do: %{
      x: int(params["x"]),
      y: int(params["y"]),
      up: params["up"] && int(params["up"]),
      opener: if(is_binary(params["opener"]), do: params["opener"])
    }

  # The entity the page drew with this href, from what it looked up; nil
  # for anything else the browser sends.
  defp entity(%{links: links, domain_focus: focus}, href) when is_binary(href) do
    Enum.find_value(links.known, fn
      {{kind, key}, %{href: ^href}} ->
        case OnticWeb.Entities.lookup(links, kind, key, focus) do
          %{} = entity -> entity
          _ -> nil
        end

      _other ->
        nil
    end)
  end

  defp entity(_assigns, _href), do: nil

  defp message(assigns, "you", id, shown) do
    text =
      case assigns.long_prompts do
        %{^id => %{text: text}} -> Asked.question(text)
        _short -> shown
      end

    {session, turn, at} = Map.get(assigns[:msg_refs] || %{}, id, {nil, nil, nil})
    at = at && DateTime.from_unix!(at, :microsecond)

    Map.merge(
      %{kind: :you, id: id, text: String.trim(text || ""), by: "owner", label: "You"},
      reference(assigns, session, at, prompt_side(id, turn))
    )
  end

  defp message(assigns, "run", id, _shown) do
    case assigns.runs[id] do
      %{reply: %{text: text}} = run when is_binary(text) ->
        Map.merge(
          %{
            kind: :run,
            id: id,
            text: OnticWeb.Markdown.copy_text(text),
            by: "agent",
            label: assigns.thread.name,
            mark: Map.get(assigns.thread, :mark),
            harness: get_in(Map.get(assigns.thread, :runs) || %{}, [:harness])
          },
          reference(assigns, run[:session], run[:at], :reply)
        )

      _none ->
        nil
    end
  end

  defp message(_assigns, _kind, _id, _shown), do: nil

  # A prompt the harness stored carries its place and its stored time; one
  # sent on this page is found by its inbox delivery.
  defp prompt_side(_id, turn) when is_integer(turn), do: :prompt
  defp prompt_side("you-s-" <> _id, _turn), do: :prompt
  defp prompt_side("you-" <> message_id, _turn), do: {:sent, message_id}
  defp prompt_side(_id, _turn), do: :prompt

  # The session that ran the message and its turn there
  # (ontic.web.threads.req.message_reference): the session the page kept
  # for it, else the live one, else the thread's newest, then the turn the
  # message's time falls in among that session and those it resumed.
  defp reference(assigns, session, at, side) do
    session = session || assigns.session_id || newest_session(assigns.thread)

    case OnticWeb.ThreadLive.Thread.turn_ref(session, at, side) do
      %{session: session, turn: turn} -> %{session: session, turn: turn, at: at}
      nil -> %{session: session, turn: nil, at: at}
    end
  end

  @doc """
  The message's reference, `/chat/<thread>?turn=<n>&session=<id>`, which
  opens the thread on that turn; nil while the message has no turn yet. A linked machine's
  message carries its own.
  """
  @spec reference_path(map(), map()) :: String.t() | nil
  def reference_path(%{reference: "" <> _ = reference}, _assigns), do: reference

  def reference_path(%{turn: turn, session: session}, %{slug: slug})
      when is_integer(turn) and is_binary(session) and is_binary(slug),
      do: "/chat/#{slug}?" <> URI.encode_query(turn: turn, session: session)

  def reference_path(_ctx, _assigns), do: nil

  @doc """
  The quote chip Ask Operator puts on the Operator's composer: the
  message, its author's mark, a label naming the author, the time and the
  thread, in that order so a cut label keeps the time ("Claude at 02:42 in
  Release prep"), and its reference, which the send puts above the quote so the
  agent knows exactly where to read (ontic.web.threads.req.message_diagnose).
  """
  @spec diagnose_quote(map(), map()) :: map()
  def diagnose_quote(ctx, assigns) do
    where = title(assigns.thread)

    label =
      [
        ctx.label,
        ctx[:at] && Ontic.Stamp.at(ctx.at),
        where != ctx.label && "in " <> where
      ]
      |> Enum.filter(&is_binary/1)
      |> Enum.join(" ")

    ctx
    |> quote_params()
    |> Map.merge(%{
      "label" => label,
      "ref" => reference_path(ctx, assigns) || (ctx.session && "/sessions/#{ctx.session}")
    })
  end

  defp title(%OnticWeb.ThreadLive.Thread{} = thread), do: OnticWeb.ThreadLive.Thread.title(thread)
  defp title(thread), do: thread.name

  # A reply on a thread with no live session names the thread's newest.
  defp newest_session(%{kind: :chat, agent: %Ontic.Agents.Agent{} = agent} = thread),
    do: Ontic.Sessions.newest_id(agent, OnticWeb.ThreadLive.Thread.thread_id(thread))

  defp newest_session(_thread), do: nil

  defp int(value) when is_integer(value), do: value
  defp int(value) when is_float(value), do: round(value)
  defp int(_value), do: 0

  @doc "The quote chip's params for the message, as the Quote pill sends them."
  @spec quote_params(map()) :: map()
  def quote_params(ctx) do
    %{"body" => ctx.text, "by" => ctx.by, "label" => ctx.label}
    |> Map.merge(%{"mark" => ctx[:mark], "harness" => ctx[:harness]})
  end

  @doc """
  Send to another agent's state: the message, the threads it can go to,
  the filter, the picked target and the note. A message of a linked thread
  carries that thread's address, which leaves it out.
  """
  @spec forward(map(), map()) :: map()
  def forward(ctx, assigns) do
    %{
      message: ctx,
      from: domain_of_thread(assigns.thread),
      targets: in_order(targets(assigns.slug) ++ linked_targets(ctx[:reference])),
      q: "",
      picked: nil,
      note: ""
    }
  end

  @doc """
  The threads something can be sent to at once from beside the thread `open`, a
  slug here or `peer:<machine>/<slug>`: `targets/1`, then `linked_targets/3`
  with each machine in reach, since nothing waits on a composer.
  """
  @spec send_targets(String.t() | nil) :: [map()]
  def send_targets(open) do
    reference =
      with "peer:" <> address <- open,
           [instance, slug] <- String.split(address, "/", parts: 2) do
        Remote.thread_path(instance, slug)
      else
        _here -> nil
      end

    in_order(targets(open) ++ linked_targets(reference, Store.list(), false))
  end

  # The chief of staff, the leads, the others, then the machines it cannot go to.
  defp in_order(targets) do
    Enum.sort_by(targets, fn target ->
      cond do
        target[:off] -> 3
        target.slug == "chief-of-staff" -> 0
        target[:lead?] -> 1
        true -> 2
      end
    end)
  end

  @doc """
  The threads a message can go to: the chief of staff, then each chat
  agent and open project or standalone thread the rail lists, workers
  left out, the open thread too, each with its mark and domain. A
  work-only host lists no personal one.
  """
  @spec targets(String.t() | nil) :: [map()]
  def targets(open) do
    groups = Shell.threads()
    rows = for key <- ["needs-you", "quiet", "working"], row <- Map.get(groups, key, []), do: row
    # The chief leads the list, also while its chat is settled and has no row.
    rows = Enum.filter(rows, &(&1[:ref] == nil and &1.slug != "chief-of-staff"))
    lookup = OnticWeb.DomainFocus.lookup()
    domains = thread_domains(for(r <- rows, r[:thread_id], do: r.thread_id))

    chief =
      case Agents.get("chief-of-staff") do
        gone when gone == nil or gone.archived_at != nil ->
          []

        agent ->
          [
            %{
              slug: agent.slug,
              label: agent.name,
              mark: Agents.Icon.mark_for(agent),
              path: "/chat/" <> agent.slug
            }
          ]
      end

    (chief ++ Enum.map(rows, &target/1))
    |> Enum.reject(&(&1.slug == open))
    |> Enum.map(&Map.put(&1, :domain, target_domain(&1, lookup, domains)))
  end

  defp target(row) do
    %{
      slug: row.slug,
      label: row.label,
      mark: row.mark,
      path: "/chat/" <> row.slug,
      thread_id: row[:thread_id],
      pm: row[:pm],
      # Only the lead of a project has its slug on the row.
      lead?: is_binary(row[:project_slug])
    }
  end

  @doc """
  The linked machines' threads a message can go to, from their snapshots: each
  lead and each open thread, workers left out, with its machine's name, and
  without the thread `reference` opens. Its slug is the one its composer has
  here (`peer:<key>`). A machine out of reach is one row that cannot be
  picked, `off` with why, and its threads' names as `words`, so a search for
  one of them says why it is not there. So is one on an Ontic too old to show
  a quote on its composer here, unless `composer?` says that none is needed.
  `address` is how POST /snaps names the thread.
  """
  @spec linked_targets(String.t() | nil, [map()], boolean()) :: [map()]
  def linked_targets(reference, peers \\ Store.list(), composer? \\ true) do
    peers
    |> Enum.filter(& &1.enabled)
    |> Enum.flat_map(fn peer ->
      threads = linked(peer)

      case off(peer, composer?) do
        nil ->
          # A note from the page goes with a picture, which a shared thread on an older Ontic refuses.
          refuses? = not composer? and not Remote.takes_files?(peer, true)
          Enum.reject(threads, &(opens?(reference, &1.path) or (&1.shared? and refuses?)))

        why ->
          words = Enum.map_join(threads, " ", & &1.label)
          slug = "machine:" <> peer.name
          [%{slug: slug, label: peer.name, words: words, off: why, domain: nil}]
      end
    end)
  end

  defp off(peer, composer?) do
    cond do
      Remote.down?(peer) -> "Out of reach"
      not composer? or Remote.takes_files?(peer, false) -> nil
      true -> "Runs an older Ontic"
    end
  end

  defp linked(peer) do
    rows = Remote.agents([peer])
    # A settled lead has no row.
    leads = Remote.shared_leads([peer])
    rows = rows ++ Enum.reject(leads, fn lead -> Enum.any?(rows, &(&1.slug == lead.slug)) end)

    for agent <- rows,
        agent.lead? or agent.open,
        agent.ref == nil and not match?("worker:" <> _, agent.peer_key),
        agent.domain == nil or agent.domain in Ontic.Fleet.Shown.peer(peer).allowed_domains or
          agent.shared? do
      %{
        slug: "peer:" <> agent.key,
        address: "peer:#{peer.name}/#{agent.slug}",
        label: agent.label,
        # A machine sends none for an agent without a pick.
        mark: agent.mark || :unknown,
        path: agent.path,
        domain: agent.domain,
        shared?: agent.shared?,
        lead?: agent.lead?,
        instance: peer.name
      }
    end
  end

  defp opens?(nil, _path), do: false
  defp opens?(reference, path), do: hd(String.split(reference, "?")) == path

  defp target_domain(%{thread_id: id}, _lookup, domains) when is_binary(id), do: domains[id]
  defp target_domain(%{slug: slug}, lookup, _domains), do: lookup.slugs[slug]

  # Each thread's domain: its project's, else its profile's.
  defp thread_domains([]), do: %{}

  defp thread_domains(ids) do
    import Ecto.Query

    Ontic.Repo.all(
      from t in Ontic.Threads.Thread,
        left_join: p in Ontic.Projects.Project,
        on: p.id == t.project_id,
        where: t.id in ^ids,
        select: {t, p.domain}
    )
    |> Map.new(fn {thread, project} -> {thread.id, project || Ontic.Threads.domain(thread)} end)
  end

  defp domain_of_thread(%{record: %Ontic.Threads.Thread{} = record}),
    do: thread_domains([record.id])[record.id]

  defp domain_of_thread(%{agent: %{} = agent}),
    do: OnticWeb.DomainFocus.lookup().agents[agent.id]

  defp domain_of_thread(%{domain: domain}), do: domain
  defp domain_of_thread(_thread), do: nil

  @doc "The targets whose name and machine hold each of the filter's words, case aside."
  @spec shown([map()], String.t()) :: [map()]
  def shown(targets, ""), do: targets

  def shown(targets, q) do
    words = q |> String.downcase() |> String.split()

    Enum.filter(targets, fn target ->
      text = String.downcase("#{target.label} #{target[:instance]} #{target[:words]}")
      Enum.all?(words, &String.contains?(text, &1))
    end)
  end

  @doc "The id of the row `target_list/1` draws for a thread's slug, after the list's `row`."
  @spec target_id(String.t(), String.t()) :: String.t()
  def target_id(row, slug), do: row <> String.replace(slug, ":", "-")

  # The whole message for the annotator, with where to read it.
  defp comment_quote(ctx, thread, reference) do
    where = thread && title(thread)
    label = if where in [nil, ctx.label], do: ctx.label, else: "#{ctx.label} in #{where}"
    Map.merge(quote_params(ctx), %{"kind" => "quote", "label" => label, "ref" => reference})
  end

  @doc "What Ask in side chat puts in the composer: /btw and the message's gist."
  @spec side_prefill(String.t()) :: String.t()
  def side_prefill(text) do
    line = text |> String.split(~r/\s+/, trim: true) |> Enum.join(" ")

    gist =
      if String.length(line) > @gist,
        do: String.slice(line, 0, @gist) <> "…",
        else: line

    ~s(/btw Regarding "#{gist}": )
  end

  # A thread that its machine only shares, or that is only read, takes neither a decision nor /btw.
  defp commands?(thread) do
    thread = thread || %{}

    Map.get(thread, :reads_only?) != true and
      (Map.get(thread, :shared?) != true or "commands" in (Map.get(thread, :takes) || []))
  end

  attr :ctx, :map, required: true
  attr :slug, :string, default: nil
  attr :diagnose?, :boolean, default: false
  attr :thread, :map, default: nil

  @doc "The menu at the message's point."
  def menu(assigns) do
    message? = assigns.ctx.kind != :entity

    assigns =
      assign(assigns,
        quote: if(message?, do: quote_params(assigns.ctx)),
        entity: assigns.ctx[:entity],
        message?: message?,
        reads_only?: Map.get(assigns.thread || %{}, :reads_only?) == true,
        commands?: commands?(assigns.thread),
        reference: message? && reference_path(assigns.ctx, %{slug: assigns.slug})
      )

    ~H"""
    <.context_menu
      id="msg-ctx-menu"
      label="Message actions"
      x={@ctx.x}
      y={@ctx.y}
      up={@ctx.up}
      opener={@ctx.opener}
      close="msg_ctx_close"
      layer={:top}
      items={image_items("msg-ctx", @ctx[:image])}
    >
      <:item
        :if={@entity}
        id="msg-ctx-entity-open"
        icon="hero-arrow-right-mini"
        navigate={@entity.href}
      >
        Open {@entity.name}
      </:item>
      <:item
        :if={@entity}
        id="msg-ctx-entity-link"
        icon="hero-link-mini"
        copy={@entity.href}
        copy_here
        on_pick={JS.push("shell_copied", value: %{what: "link"})}
      >
        Copy link
      </:item>
      <:item
        :if={@entity && @entity.kind in [:thread, :session]}
        id="msg-ctx-entity-id"
        icon="hero-hashtag-mini"
        copy={@entity.id}
        on_pick={
          JS.push("shell_copied",
            value: %{what: if(@entity.kind == :session, do: "session_id", else: "id")}
          )
        }
      >
        Copy id
      </:item>
      <:item
        :if={@message? and !@reads_only?}
        id="msg-ctx-quote"
        separated={@entity != nil or @ctx[:image] != nil}
        icon="hero-chat-bubble-bottom-center-text-mini"
        on_pick={
          JS.push("chip-add", value: Map.put(@quote, "kind", "quote"))
          |> JS.focus(to: "#composer-input")
        }
      >
        Quote in reply
      </:item>
      <:item
        :if={@message? and !Map.get(@thread, :shared?)}
        id="msg-ctx-comment"
        icon="hero-pencil-square-mini"
        on_pick={
          JS.dispatch("ontic:snap", detail: %{quote: comment_quote(@ctx, @thread, @reference)})
        }
      >
        Comment
      </:item>
      <:item
        :if={@message?}
        id="msg-ctx-copy"
        icon="hero-document-duplicate-mini"
        copy={@ctx.text}
        on_pick={JS.push("shell_copied", value: %{what: "message"})}
      >
        Copy message
      </:item>
      <:item
        :if={@message? and @reference}
        id="msg-ctx-reference"
        icon="hero-link-mini"
        copy={@reference}
        copy_here
        on_pick={JS.push("shell_copied", value: %{what: "reference"})}
      >
        Copy reference
      </:item>
      <:item
        :if={@message?}
        id="msg-ctx-forward"
        icon="hero-paper-airplane-mini"
        on_pick={JS.push("msg_ctx_pick", value: %{do: "forward"})}
      >
        Send to another agent
      </:item>
      <:item
        :if={@message? and match?(%{kind: :chat}, @thread) and @commands?}
        id="msg-ctx-side"
        icon="hero-chat-bubble-left-right-mini"
        on_pick={
          JS.dispatch("ontic:prefill",
            to: "#composer-input",
            detail: %{text: side_prefill(@ctx.text)}
          )
        }
      >
        Ask in side chat
      </:item>
      <:item
        :if={@message? and match?(%{project: %{}}, @thread) and @commands?}
        id="msg-ctx-decision"
        icon="hero-check-circle-mini"
        on_pick={JS.push("msg_ctx_pick", value: %{do: "decision"})}
      >
        Make decision
      </:item>
      <:item
        :if={@message? and match?(%OnticWeb.ThreadLive.Thread{}, @thread)}
        id="msg-ctx-new-thread"
        icon="hero-pencil-square-mini"
        on_pick={JS.push("msg_ctx_pick", value: %{do: "new_thread"})}
      >
        Send in new thread
      </:item>
      <:item
        :if={@message?}
        id="msg-ctx-turns"
        icon="hero-list-bullet-mini"
        on_pick={open_sheet("turn-index")}
      >
        Jump to turn
      </:item>
      <:item
        :if={@message? and @diagnose?}
        id="msg-ctx-diagnose"
        separated
        icon="hero-magnifying-glass-mini"
        on_pick={JS.push("msg_ctx_pick", value: %{do: "diagnose"})}
      >
        Ask Operator about this
      </:item>
    </.context_menu>
    """
  end

  attr :id, :string, required: true
  attr :row, :string, required: true, doc: "each row's id before its thread's slug"
  attr :targets, :list, required: true, doc: "`targets/1`'s threads, filtered by `shown/2`"
  attr :picked, :string, default: nil
  attr :on_pick, :string, required: true
  attr :target, :any, default: nil
  attr :class, :any, default: nil

  @doc """
  The threads something can go to, one lit: Send to another agent's and the
  page annotator's. A pick sends `on_pick` with the thread's slug. A linked
  machine's thread wears that machine's name, and a machine that takes
  none now is a row that is off and says why.
  """
  def target_list(assigns) do
    ~H"""
    <div
      id={@id}
      role="listbox"
      aria-label="Agents and threads"
      class={["grid grid-cols-1 content-start gap-0.5 overflow-y-auto overscroll-contain", @class]}
    >
      <p :if={@targets == []} class="px-2 py-2 text-meta text-graphite">
        No agent or thread matches.
      </p>
      <%!-- The picked row lights with current_bar's ink bar, never an ink
      fill, so the agent's mark and the domain tag keep their floors. --%>
      <button
        :for={target <- @targets}
        id={target_id(@row, target.slug)}
        type="button"
        role="option"
        disabled={target[:off] != nil}
        aria-selected={to_string(@picked == target.slug)}
        phx-click={@on_pick}
        phx-target={@target}
        phx-value-slug={target.slug}
        class={[
          "flex min-h-(--o-hit) w-full cursor-pointer items-center gap-2.5 rounded-md px-2.5 text-left text-body-sm text-ink outline-none",
          "transition-colors duration-(--o-dur-fast) hover:bg-hover focus-visible:bg-hover desk:min-h-(--o-control)",
          "aria-selected:font-semibold disabled:cursor-default disabled:text-graphite disabled:hover:bg-transparent",
          current_bar(:row)
        ]}
      >
        <.agent_mark :if={!target[:off]} mark={target.mark} size={20} />
        <.icon
          :if={target[:off]}
          name="hero-server-stack-mini"
          class="mx-0.5 size-4 shrink-0 text-icon"
        />
        <%!-- The drawer is narrow, so there the tags take a line of their own before they cut
        the name. --%>
        <span class="contents desk:flex desk:min-w-0 desk:flex-1 desk:flex-wrap desk:items-center desk:gap-x-2.5 desk:gap-y-0.5 desk:py-1">
          <span data-label class="min-w-0 flex-1 truncate desk:max-w-full desk:flex-auto">
            {target.label}
          </span>
          <span class="contents desk:flex desk:max-w-full desk:items-center desk:gap-2.5">
            <.instance_tag
              :if={target[:instance]}
              name={target.instance}
              variant={:pill}
              class="max-w-2/5 shrink-0 desk:max-w-full desk:shrink"
            />
            <.lamp :if={target[:off]} kind="quiet" variant={:text} class="shrink-0" data-offline>
              {target.off}
            </.lamp>
            <.domain_tag :if={target.domain} domain={target.domain} class="shrink-0" />
          </span>
        </span>
      </button>
    </div>
    """
  end

  attr :forward, :map, required: true

  @doc """
  Send to another agent, #forward-message-sheet: the quote, a field that
  filters the threads by name, the threads with their marks and domains,
  a line when the pick crosses from Personal to Work, a note, and Open.
  """
  def forward_sheet(assigns) do
    forward = assigns.forward
    picked = forward.picked && Enum.find(forward.targets, &(&1.slug == forward.picked))

    assigns =
      assign(assigns,
        shown: shown(forward.targets, forward.q),
        picked: picked,
        crosses?: forward.from == :personal and picked != nil and picked.domain == :work
      )

    ~H"""
    <.sheet
      id="forward-message-sheet"
      close="msg_forward_close"
      desk={:drawer}
      detents={[:medium, :large]}
      focus="#forward-message-q"
      pad={false}
      role="dialog"
      aria-label="Send to another agent"
    >
      <.form
        for={%{}}
        id="forward-message-form"
        phx-change="msg_forward_change"
        phx-submit="msg_forward_send"
        class="flex min-h-0 flex-1 flex-col"
      >
        <div class="grid gap-3 border-b border-line px-4 pt-1 pb-3 desk:pt-4">
          <h2 class="text-body font-semibold text-ink">Send to another agent</h2>
          <blockquote
            id="forward-message-quote"
            class="line-clamp-3 border-l-2 border-line-strong pl-3 text-meta text-ink-2 wrap-anywhere"
          >
            {@forward.message.text}
          </blockquote>
          <.input
            id="forward-message-q"
            name="q"
            value={@forward.q}
            label="Send to"
            placeholder="Find an agent or thread"
            autocomplete="off"
            phx-debounce="100"
          />
        </div>
        <.target_list
          id="forward-message-targets"
          row="forward-target-"
          targets={@shown}
          picked={@forward.picked}
          on_pick="msg_forward_pick"
          class="min-h-0 flex-1 px-2 py-2"
        />
        <div class="grid gap-3 border-t border-line px-4 pt-3 pb-safe-sheet desk:pb-4">
          <.lamp
            :if={@crosses?}
            id="forward-message-crosses"
            kind="turn"
            variant={:text}
          >
            Crosses from Personal to Work
          </.lamp>
          <.input
            id="forward-message-note"
            name="note"
            type="textarea"
            rows="2"
            value={@forward.note}
            label="Note"
            placeholder="Add what you want them to do with it"
          />
          <div class="flex justify-end gap-2">
            <.button
              id="forward-message-cancel"
              type="button"
              intent={:tertiary}
              size="sm"
              phx-click="msg_forward_close"
            >
              Cancel
            </.button>
            <.button
              id="forward-message-send"
              type="submit"
              intent={:primary}
              size="sm"
              disabled={@picked == nil}
            >
              {if(@picked, do: "Open " <> @picked.label, else: "Pick a thread")}
            </.button>
          </div>
        </div>
      </.form>
    </.sheet>
    """
  end
end
