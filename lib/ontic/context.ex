defmodule Ontic.Context do
  @moduledoc """
  What a fresh session knows when it starts: the context block (assembled from
  `Ontic.Context.Snapshot`), the since list (`Ontic.Context.Since`) and the
  handoff (`Ontic.Context.Handoff`)
  (ontic.runtime.session.req.context_block, .since_list and .handoff).

  `block/4` builds the block from Ontic's records and the time it is given, so
  equal records and an equal time give a byte-identical block. It is wrapped in
  `<ontic-context>` and holds the project brief (or global cross-project world
  memory when `project` is nil), standing facts across approved non-activity
  kinds within 6,000 tokens, open commitments and agent promises, active PR
  watches, active standing watches and routines, open conflicts, open asks,
  live/stuck workers, in-flight helpers, the latest session checkpoint, active
  threads, the since list, the handoff where one applies, and the line naming
  the previous session.

  A work profile's block holds nothing from the personal domain, and no block
  holds a retired fact's value, an eval question, or raw untrusted external
  strings (such as GitHub PR titles or pending item summaries). Equal records,
  an equal transcript and an equal time give an equal block.
  """
  import Ecto.Query

  alias Ontic.{Agents, Harness, Paths}
  alias Ontic.Agents.Agent
  alias Ontic.Context.{Checkpoint, Handoff, LeadElsewhere, Since, Snapshot}
  alias Ontic.Ontology.Node
  alias Ontic.Projects.{Lead, Project}
  alias Ontic.Runtime.Records
  alias Ontic.Sessions.Session

  @decision_days 30
  @handoff ~w(crashed hung host_restarted quota login_expired)a
  # The ends after which a fresh session started because the harness session
  # could not resume, or ran on another harness, or the owner handed the thread
  # off to a fresh session, so it carries the turns.
  @carry ~w(restarted harness_switched handed_off idle crashed hung host_restarted quota login_expired)a

  @doc """
  The context block of a fresh session of `agent` on `project` (nil for an
  agent with no project), at `now`. Options: `:domain`, the domain of the
  session's profile (default :work), `:previous`, the agent's previous
  session, `:tools`, the grants of the version the session runs (default
  the agent's current version's), which decide the tools the block names,
  and `:thread_id`, the project thread the session runs in (nil
  for the canonical chat; default the previous session's). The since list
  starts at the last visit to that thread (anchored on the previous session's
  last turn on rotation), and the brief's Active threads leave that thread out.
  """
  @spec block(Agent.t(), Project.t() | nil, DateTime.t(), keyword()) :: String.t()
  def block(%Agent{} = agent, project, now, opts \\ []),
    do: agent |> build(project, now, opts) |> elem(0)

  @doc """
  The context block `block/4` builds, with the handoff it carries (nil for
  none), so the launch can record which session handed off to it.
  """
  @spec build(Agent.t(), Project.t() | nil, DateTime.t(), keyword()) ::
          {String.t(), map() | nil}
  def build(%Agent{} = agent, project, now, opts \\ []) do
    {render, handoff} = prepare(agent, project, now, opts)
    {block, _pins} = render.(Keyword.get(opts, :domain, :work), now)
    {block, handoff}
  end

  @doc "Keep launch history fixed but select the brief's claims when the prompt goes out."
  def prepare(agent, project, now, opts) do
    domain = Keyword.get(opts, :domain, :work)
    previous = Keyword.get(opts, :previous)
    thread_id = Keyword.get_lazy(opts, :thread_id, fn -> previous && previous.thread_id end)
    grants = Keyword.get_lazy(opts, :tools, fn -> grants(agent) end)
    renamed? = Ontic.Operator.before_rename?(previous)

    handoff =
      previous &&
        handoff(previous, domain: domain, grants: grants)

    checkpoint_in_handoff? =
      match?(%{carried: [_ | _]}, handoff) and
        Enum.any?(handoff.carried, &(&1 == "### Session checkpoint"))

    history = [
      setup_section(Keyword.get(opts, :worktree_problem)),
      since_section(Since.build(agent, now, domain, thread_id, previous: previous)),
      handoff_section(handoff),
      previous && [previous_line(previous, grants)]
    ]

    render = fn current, at ->
      snapshot =
        Snapshot.build(
          agent: agent,
          project: project,
          thread_id: thread_id,
          domain: current,
          now: at
        )
        |> Map.update!(:checkpoint, &Handoff.own_name(&1, renamed?))

      brief =
        render_brief(
          snapshot,
          Keyword.get(opts, :worktree),
          grants,
          checkpoint_in_handoff? and current == domain
        )

      sections = if current == domain, do: [brief | history], else: [brief]
      {wrap(sections), snapshot.facts.pins}
    end

    {render, handoff}
  end

  defp setup_section(nil), do: nil

  defp setup_section(problem),
    do: ["## Worktree setup", "Making your worktree reported a problem: #{problem}"]

  @doc false
  def wrap(sections) do
    sections =
      sections
      |> Enum.reject(&(&1 in [nil, []]))
      |> Enum.map(&(&1 |> Enum.join("\n") |> escape_tags()))

    ["<ontic-context>" | sections]
    |> Kernel.++(["</ontic-context>"])
    |> Enum.join("\n\n")
    |> Ontic.Runtime.Inbox.escape_headers()
  end

  # A fact that holds the block's own end tag must not end it.
  defp escape_tags(text),
    do: String.replace(text, ~r/<(?=\s*\/?\s*ontic-context)/iu, "<\u2060")

  @doc false
  def add(nil, lines), do: wrap([lines])

  def add(block, lines) do
    ["<ontic-context>\n\n" <> section, rest] =
      [lines] |> wrap() |> String.split("\n\n</ontic-context>", parts: 2)

    String.replace_suffix(block, "</ontic-context>", section <> "\n\n</ontic-context>" <> rest)
  end

  @doc "The since list of `agent` at `now`; see `Ontic.Context.Since`."
  @spec since(Agent.t(), DateTime.t(), :work | :personal) :: Since.t()
  defdelegate since(agent, now, domain), to: Since, as: :build

  @doc """
  The handoff from `previous`, or nil when it carries nothing.

  When `previous` ended as crashed, hung, host_restarted, quota or
  login_expired, it holds the reason, the interrupted turn's seq and start,
  and the tools in flight in the last events Ontic saw. With `:domain`, the
  new session's, and `previous` ended as restarted, harness_switched,
  handed_off or any end its harness session could have resumed from, `:carried`
  holds the turns `Ontic.Context.Handoff.carry/3` carries (or its checkpoint
  fallback), or nil when it carries none; with `:grants`, the new session's,
  its note names `conversations_read` only when they hold it. Call it only for
  a session that starts fresh.
  """
  @spec handoff(Session.t(), keyword()) :: map() | nil
  def handoff(%Session{end_reason: reason} = previous, opts \\ []) do
    interrupted = if reason in @handoff, do: interrupted(previous)

    deploy_receipt =
      if reason == :host_restarted do
        Ontic.Ops.ShipReceipt.latest_for_session(previous.id)
      end

    carried =
      case Keyword.get(opts, :domain) do
        domain when domain != nil and reason in @carry ->
          read? =
            case Keyword.fetch(opts, :grants) do
              {:ok, grants} -> Ontic.Tools.grants?(grants, "conversations.read")
              :error -> true
            end

          Handoff.carry(previous, domain, read?)

        _none ->
          nil
      end

    if interrupted || carried || deploy_receipt do
      (interrupted || %{reason: reason})
      |> Map.put(:carried, carried)
      |> then(fn map ->
        if deploy_receipt, do: Map.put(map, :deploy_receipt, deploy_receipt), else: map
      end)
    end
  end

  defp interrupted(previous) do
    turn = Records.last_turn(previous.id)

    tools =
      case {turn, Records.tools_in_flight(previous.id)} do
        {%{seq: seq}, %{turn_seq: seq, tools: tools}} -> tools
        _ -> []
      end

    %{
      reason: previous.end_reason,
      turn: turn && turn.seq,
      started_at: turn && turn.started_at,
      tools: tools
    }
  end

  @doc """
  The line that names a previous session for the next one. It points at
  `conversations_read` only when `grants` hold `conversations.read`, so
  the block never promises a tool the session lacks
  (ontic.runtime.session.req.granted_hints).
  """
  @spec previous_line(Session.t(), [String.t()]) :: String.t()
  def previous_line(%Session{} = previous, grants) do
    started =
      "Your previous session is the #{Harness.label(previous.harness)} session started " <>
        hhmm(previous.started_at || previous.inserted_at)

    if Ontic.Tools.grants?(grants, "conversations.read"),
      do: started <> "; read it with conversations_read if you need it.",
      else: started <> "."
  end

  defp grants(%Agent{} = agent), do: Agents.current_version(agent).tools || []

  ## The brief

  defp render_brief(snapshot, worktree, grants, skip_checkpoint?) do
    header = brief_header(snapshot.project, snapshot.domain, worktree, grants)
    fact_lines = render_facts(snapshot.facts, snapshot.now, snapshot.project)

    checkpoint_lines =
      if skip_checkpoint?, do: [], else: render_checkpoint(snapshot.checkpoint)

    header ++
      fact_lines ++
      plain_section("## Open commitments", render_commitments(snapshot.commitments)) ++
      plain_section("## Watched PRs", render_pr_watches(snapshot.pr_watches)) ++
      plain_section("## Active watches & routines", render_watches(snapshot.watches)) ++
      plain_section("## Open conflicts", render_conflicts(snapshot.conflicts)) ++
      plain_section("## Open asks", render_asks(snapshot.asks)) ++
      plain_section("## Workers", render_workers(snapshot.workers)) ++
      plain_section("## Active helpers", render_helpers(snapshot.helpers)) ++
      checkpoint_lines ++
      render_active_threads(snapshot.active_threads)
  end

  defp brief_header(nil, _domain, _worktree, grants) do
    if Ontic.Tools.grants?(grants, "projects.list"),
      do: ["# No project", "You serve every project; read them with projects.list."],
      else: ["# No project"]
  end

  defp brief_header(%Project{} = project, domain, worktree, _grants) do
    lead = Lead.chat(project)

    [
      "# #{project.name}",
      "Kind: #{project.kind}. Domain: #{project.domain}. PM: #{(lead && lead.name) || "none"}.",
      "Shared folder: #{Paths.shared_dir(Ontic.Projects.Project.folder(project))}. Documents for this project's other agents go there."
    ] ++ List.wrap(LeadElsewhere.sentence(project)) ++ repo_lines(project, domain, worktree)
  end

  @doc false
  def claims(project, domain, now), do: claims(project, domain, now, %{})

  def claims(project, domain, now, prior, opts \\ []) do
    facts = Snapshot.build_facts(project, domain, now, prior, Snapshot.brief_tokens(), opts)
    {render_facts(facts, now, project), facts.pins}
  end

  defp render_facts(%{start_list: lines} = facts, _now, _project),
    do: Ontic.Memory.StartList.render(lines, facts.total_count - facts.kept_count)

  defp render_facts(facts, now, project) do
    ref_title = if project, do: "## Reference facts", else: "## Standing facts"

    section("## Project state", facts.project_state) ++
      section("## People", facts.people) ++
      section(decisions_title(facts.decisions, now), facts.decisions) ++
      section(ref_title, facts.reference) ++
      brief_footer(facts.total_count, facts.kept_count)
  end

  # Decisions keep their 30-day title until an older one the owner confirmed
  # shows too.
  defp decisions_title(decisions, now) do
    cutoff = DateTime.add(now, -@decision_days * 86_400, :second)

    if Enum.any?(decisions, &(DateTime.compare(&1.at, cutoff) == :lt)),
      do:
        "## Decisions, last #{@decision_days} days and older ones #{Ontic.Identity.display_name()} confirmed",
      else: "## Decisions, last #{@decision_days} days"
  end

  @citation_note "Facts listed above are ready to cite as [[f-...]]; use ontology_get only to drill into an unlisted id or full history."

  defp brief_footer(0, _kept), do: []

  defp brief_footer(total, kept) when total > kept do
    left_out = total - kept

    [
      "",
      "#{left_out} older #{if left_out == 1, do: "line", else: "lines"} left out to fit. " <>
        "Find them with ontology_search or ontology_facts.",
      @citation_note
    ]
  end

  defp brief_footer(_total, _kept), do: ["", @citation_note]

  # The repo and its board, read only, from records alone: a repo project's
  # checkout and its linked companion or checkout board. A work brief names neither when
  # the folder lies under a personal board or project. A session bound to a
  # worktree of the checkout reads that worktree instead, where it edits.
  defp repo_lines(%Project{workdir: "/" <> _ = workdir} = project, domain, worktree) do
    path = Path.expand(workdir)

    shared = Ontic.Domains.shared_project_id(domain, project.id)
    scope = if shared, do: {:agent, :work, shared}, else: {:agent, domain}

    if Ontic.Bw.allow_path(path, scope) == :ok do
      boards = Ontic.Bw.Boards.entries()
      board = companion_board(project, boards) || Enum.find(boards, &(&1.path == path))

      [
        repo_line(project, path, worktree),
        board && (domain == :personal or board.domain == :work or shared != nil) &&
          Ontic.Bw.allow_path(board.path, scope) == :ok &&
          "Beadwork board: #{board.path} (read tickets with bw_list and bw_show)."
      ]
      |> Enum.filter(&is_binary/1)
    else
      []
    end
  end

  defp repo_lines(_project, _domain, _worktree), do: []

  defp companion_board(%Project{id: id}, boards) when is_binary(id) do
    path = Ontic.Bw.Links.companion(id)

    with %{path: ^path} = board <- Enum.find(boards, &(&1.path == path)),
         %Project{id: ^id} <- Ontic.Bw.Links.owner(path) do
      board
    else
      _ -> nil
    end
  end

  defp companion_board(_, _), do: nil

  defp repo_line(_project, path, "/" <> _ = worktree) do
    worktree = Path.expand(worktree)

    "Repo: #{path}. You work in its worktree #{worktree}, on a branch of its own. " <>
      "Read #{worktree}/AGENTS.md when you start, and edit code there."
  end

  defp repo_line(%Project{repo_key: nil}, _path, _worktree), do: nil

  defp repo_line(_project, path, _worktree) do
    "Repo: #{path}. Read files and run quick read-only checks directly."
  end

  @doc "The tokens a line counts, at four bytes a token, rounded up."
  @spec tokens(String.t()) :: non_neg_integer()
  defdelegate tokens(text), to: Snapshot

  defp section(_title, []), do: []
  defp section(title, lines), do: ["", title | Enum.map(lines, & &1.text)]

  defp plain_section(_title, []), do: []
  defp plain_section(title, lines), do: ["", title | lines]

  defp render_commitments(commitments) do
    Enum.map(commitments, fn
      %{kind: :ticket} = c ->
        fail = if is_binary(c.failure) and c.failure != "", do: " (issue: #{c.failure})", else: ""
        "- [#{c.ref} #{c.status}] #{c.summary}#{fail}"

      %{kind: :promise} = p ->
        due = if p.due_at, do: " (due #{stamp(p.due_at)})", else: ""
        next = if p.next_action, do: " — next: #{p.next_action}", else: ""
        "- [promise #{p.status}] #{p.summary}#{due}#{next}"
    end)
  end

  # Never include untrusted raw GitHub PR titles in prompts; emit enum state only.
  defp render_pr_watches(pr_watches) do
    Enum.map(pr_watches, fn w ->
      parts =
        [
          w.checks_state && "checks #{w.checks_state}",
          w.review_state && "review #{w.review_state}",
          w.mergeable == :conflicting && "merge conflict"
        ]
        |> Enum.filter(&is_binary/1)

      state = if parts == [], do: "watching", else: Enum.join(parts, ", ")
      wake = if w.wake_on != [], do: " (wake on: #{Enum.join(w.wake_on, ", ")})", else: ""
      "- #{w.repo_slug}##{w.pr_number}: #{state}#{wake}"
    end)
  end

  defp render_watches(watches) do
    Enum.map(watches, fn w ->
      kind_label =
        case w.watch_kind do
          :routine -> "routine (#{w.cron})"
          other -> to_string(other)
        end

      next = if w.next_run_at, do: ", next #{stamp(w.next_run_at)}", else: ""
      finding = if w.last_finding, do: " — #{w.last_finding}", else: ""
      status = if w.status == :paused, do: " [paused]", else: ""
      "- #{w.label} [#{kind_label}]#{status}#{next}#{finding}"
    end)
  end

  defp render_conflicts(conflicts) do
    for %{a: a, b: b} <- conflicts, do: "- [[#{a}]] conflicts with [[#{b}]]"
  end

  defp render_asks(asks) do
    for ask <- asks do
      ref = if ask.ref, do: " " <> ask.ref, else: ""
      target = if ask.target, do: " on " <> ask.target, else: ""
      "- #{ask.kind}#{ref}#{target}"
    end
  end

  defp render_workers(workers) do
    Enum.map(workers, fn w ->
      title = if is_binary(w.title) and w.title != "", do: " (#{w.title})", else: ""
      stage = if w.stage, do: ", #{w.stage}", else: ""
      pr = if w.pr_number, do: ", PR ##{w.pr_number}", else: ""
      err = if is_binary(w.error) and w.error != "", do: " — #{w.error}", else: ""
      "- #{w.ticket_ref}#{title}: #{w.status}#{stage}#{pr} on #{Harness.label(w.harness)}#{err}"
    end)
  end

  defp render_helpers(helpers) do
    Enum.map(helpers, fn h ->
      extra =
        cond do
          h.council_topic ->
            role = if h.council_role, do: " (#{h.council_role})", else: ""
            " [council: #{h.council_topic}#{role}]"

          h.title ->
            " — #{h.title}"

          true ->
            ""
        end

      "- #{h.label}: #{h.status}#{extra}"
    end)
  end

  defp render_checkpoint(nil), do: []

  defp render_checkpoint(%Checkpoint{} = cp) do
    body =
      List.wrap(cp.summary) ++
        Enum.map(cp.open_loops || [], &("- Open loop: " <> &1)) ++
        Enum.map(cp.watch_findings || [], &("- Watch finding: " <> &1))

    if body == [] do
      []
    else
      ["", "## Last session checkpoint (#{stamp(cp.inserted_at)})" | body]
    end
  end

  defp render_active_threads([]), do: []

  defp render_active_threads(threads) do
    lines =
      Enum.map(threads, fn t ->
        "- #{t.title} (#{t.id}): #{Harness.label(t.harness)}, #{t.state_label}"
      end)

    [
      "",
      "## Active threads",
      "Other chats with this project's PM. Reach one with messages_send to its id."
      | lines
    ]
  end

  ## Since, handoff and previous session

  defp since_section(%{from: nil}), do: nil

  defp since_section(since) do
    lines =
      Enum.flat_map(since.kinds, fn %{kind: kind, count: count, newest: newest} ->
        ["- #{kind}: #{count} new" | Enum.map(newest, &("  " <> &1.text))]
      end) ++
        Enum.map(
          since.changed,
          &("- Replaced or changed: " <> String.trim_leading(&1.text, "- "))
        ) ++
        Enum.map(since.conflicts, &"- Conflict opened: [[#{&1.a}]] and [[#{&1.b}]]") ++
        Enum.map(since.workers, &"- Worker #{&1.ticket_ref} #{&1.state} (#{&1.reason})") ++
        Enum.map(
          since.pending,
          &"- Waiting on #{Ontic.Identity.display_name()}: #{&1.kind}#{if &1.ref, do: " " <> &1.ref, else: ""}"
        ) ++
        Enum.map(since.quota_turns, &"- Turn #{&1.seq} ended on a quota at #{stamp(&1.ended_at)}")

    header = "## Since you were here (#{stamp(since.from)})"
    if lines == [], do: [header, "Nothing new."], else: [header | lines]
  end

  defp handoff_section(nil), do: nil

  defp handoff_section(%{} = h),
    do:
      ["## Handoff" | interrupted_line(h)] ++
        deploy_receipt_lines(h[:deploy_receipt]) ++ carried_lines(h.carried)

  defp deploy_receipt_lines(nil), do: []
  defp deploy_receipt_lines(receipt), do: Ontic.Ops.ShipReceipt.handoff_lines(receipt)

  defp interrupted_line(%{turn: nil, reason: reason}),
    do: ["Your previous session ended as #{reason} before its first turn."]

  defp interrupted_line(%{turn: turn} = h) do
    tools =
      case h.tools do
        [] -> "no tool call in flight"
        tools -> Enum.join(tools, ", ") <> " in flight"
      end

    [
      "Your previous session ended as #{h.reason} in turn #{turn}, which started at " <>
        "#{hhmm(h.started_at)}, with #{tools}."
    ]
  end

  defp interrupted_line(%{}), do: []

  defp carried_lines(nil), do: []

  defp carried_lines(lines),
    do: [
      "Your previous session's last turns follow, so you can carry on where it stopped." | lines
    ]

  ## Facts as lines (shared with Ontic.Context.Since)

  @doc false
  # The facts of `query` (bound as :fact) that a session on `domain` sees
  # and that stand at `now`, newest first, each as a line with its ref.
  @spec fact_lines(Ecto.Query.t(), :work | :personal, DateTime.t()) :: [map()]
  def fact_lines(query, domain, now) do
    rows =
      from([fact: f] in query,
        join: s in Node,
        as: :subject,
        on: s.id == f.subject_id,
        left_join: o in Node,
        as: :object,
        on: o.id == f.object_node_id,
        where: f.inserted_at <= ^now
      )
      |> Snapshot.line_rows()

    seen = visible(Enum.map(rows, & &1.id), domain, now)
    for row <- rows, Map.has_key?(seen, row.id), do: Snapshot.format_fact_line(row)
  end

  @doc false
  # The facts among `ids` a session on `domain` sees and that stand,
  # as id => ref.
  @spec visible([String.t()], :work | :personal, DateTime.t()) :: %{String.t() => String.t()}
  def visible(ids, domain, now) do
    for {id, %{ref: ref, standing?: true}} <-
          Ontic.Tools.Visible.facts(visibility(domain, now), ids),
        into: %{},
        do: {id, ref}
  end

  defp visibility(domain, now) do
    %Ontic.Tools.Context{
      session: nil,
      agent: nil,
      version: nil,
      turn: nil,
      actor: nil,
      scope: {:agent, domain},
      now: now
    }
  end

  # Times read in UTC, so a block is the same on every machine.
  defp hhmm(%DateTime{} = at), do: Calendar.strftime(at, "%H:%M")
  defp stamp(%DateTime{} = at), do: Calendar.strftime(at, "%Y-%m-%d %H:%M UTC")
end
